# Demo data for the script runner pages, for development only.
#
#     mix run priv/repo/script_runner_seeds.exs
#
# Builds a "gateway" product in the NervesTeam org with 15,000 devices, five
# deployment groups, three support scripts, and nine script runs between 500 and
# 15,000 devices each, covering every state the run pages draw:
#
#   * completed runs with every device outcome, including output that was printed,
#     output that was empty, and output removed after the retention period
#   * a run in progress, a run not yet started, and a rerun of an earlier run
#   * runs targeted by tags (every tag and any tag), identifiers (with unmatched
#     ones) and deployment groups
#
# The other NervesTeam products have no runs, which is the "no runs yet" page.
#
# Running it again keeps the devices, groups and scripts and rebuilds the runs,
# so it also puts the in-progress runs back where they started.
#
# The in-progress and not-started runs are held still on purpose. Each gets a
# dispatcher job scheduled a year out, so `RequeueStrandedScriptRunners` sees a
# live pacer and leaves them alone. Without it the dispatcher would work through
# them within minutes, and since none of these devices is really connected, every
# one would come back offline or timed out. Delete those `oban_jobs` rows to let a
# run move.
#
# Logs in as nerveshub@nerves-hub.org / nerveshubweb, created by seeds.exs.

import Ecto.Query

alias NervesHub.Accounts.Org
alias NervesHub.Accounts.User
alias NervesHub.Devices.Device
alias NervesHub.Firmwares.Firmware
alias NervesHub.Fixtures
alias NervesHub.ManagedDeployments.DeploymentGroup
alias NervesHub.Products.Product
alias NervesHub.Repo
alias NervesHub.ScriptRunners.ScriptRunner
alias NervesHub.ScriptRunners.ScriptRunnerDevice
alias NervesHub.ScriptRunnerSeeds, as: Seeds
alias NervesHub.Scripts
alias NervesHub.Scripts.Script
alias NervesHub.Workers.ScriptRunnerDispatch

if Mix.env() != :dev do
  Mix.raise("script_runner_seeds.exs only runs in dev, not #{Mix.env()}")
end

defmodule NervesHub.ScriptRunnerSeeds do
  @moduledoc false

  import Ecto.Query

  alias NervesHub.Repo
  alias NervesHub.ScriptRunners.ScriptRunner

  @device_total 15_000
  @chunk 2_000

  def device_total(), do: @device_total

  def identifier(index), do: "gw-" <> String.pad_leading(Integer.to_string(index, 16), 6, "0")

  # Every device's tags and group follow from its index, so the targeting counts
  # are the same on every machine:
  #
  #   production 12,000 · staging 2,000 · bench 1,000
  #   cellular two in three · eu / us alternating · beta one in twenty-five
  def tags(index) do
    stage =
      cond do
        index < 12_000 -> "production"
        index < 14_000 -> "staging"
        true -> "bench"
      end

    link = if rem(index, 3) == 0, do: "wifi", else: "cellular"
    region = if rem(index, 2) == 0, do: "eu", else: "us"
    beta = if rem(index, 25) == 0, do: ["beta"], else: []

    [stage, link, region] ++ beta
  end

  def group_name(index) do
    cond do
      index < 12_000 and rem(index, 20) == 0 -> "Field trial"
      index < 12_000 and rem(index, 2) == 0 -> "Production · EU"
      index < 12_000 -> "Production · US"
      index < 14_000 -> "Staging"
      true -> "Bench"
    end
  end

  def insert_devices(org, product, firmware, groups) do
    now = NaiveDateTime.utc_now(:second)
    {:ok, metadata} = NervesHub.Firmwares.metadata_from_firmware(firmware)
    metadata = Map.put(metadata, :fwup_version, "1.10.2")

    0..(@device_total - 1)
    |> Stream.map(fn index ->
      %{
        org_id: org.id,
        product_id: product.id,
        deployment_id: Map.fetch!(groups, group_name(index)),
        identifier: identifier(index),
        tags: tags(index),
        status: "provisioned",
        firmware_metadata: metadata,
        first_seen_at: NaiveDateTime.add(now, -rem(index, 90), :day),
        inserted_at: now,
        updated_at: now
      }
    end)
    |> Stream.chunk_every(@chunk)
    |> Enum.each(&Repo.insert_all("devices", &1))
  end

  # About 94% connected. Two in a hundred run a client too old for scripts, which
  # is what the run pages call unsupported.
  def insert_connections(org, product) do
    now = NaiveDateTime.utc_now(:second)

    from(d in Device, where: d.product_id == ^product.id, select: {d.id, d.identifier})
    |> Repo.all()
    |> Stream.with_index()
    |> Stream.map(fn {{device_id, _identifier}, index} ->
      connected? = rem(index * 7, 100) >= 6

      %{
        id: Ecto.UUID.bingenerate(),
        device_id: device_id,
        org_id: org.id,
        product_id: product.id,
        status: if(connected?, do: "connected", else: "disconnected"),
        established_at: NaiveDateTime.add(now, -rem(index, 72), :hour),
        last_seen_at: if(connected?, do: now, else: NaiveDateTime.add(now, -rem(index, 9) - 1, :day)),
        disconnected_at: if(!connected?, do: NaiveDateTime.add(now, -rem(index, 9) - 1, :day)),
        lib: "nerves_hub_link",
        lib_version: if(rem(index, 50) == 7, do: "2.2.0", else: "2.7.1"),
        network_interface: if(rem(index, 3) == 0, do: "wifi", else: "cellular")
      }
    end)
    |> Stream.chunk_every(@chunk)
    |> Enum.each(&Repo.insert_all("latest_device_connections", &1))
  end

  @doc """
  Insert one run and a row for each of its devices.

  `mix` is a list of `{status, weight}` the devices are split across. `output`
  is called with the device's identifier for each completed device.
  """
  def insert_run(product, user, attrs, devices, mix, output) do
    runner =
      Repo.insert!(%ScriptRunner{
        product_id: product.id,
        created_by_id: user.id,
        rerun_of_id: attrs[:rerun_of_id],
        name: attrs.name,
        description: attrs.description,
        text: attrs.text,
        language: attrs.language,
        filter_type: attrs.filter_type,
        filter: struct(ScriptRunner.Filter, attrs.filter),
        status: attrs.status,
        device_count: length(devices),
        started_at: attrs[:started_at],
        finished_at: attrs[:finished_at],
        inserted_at: DateTime.to_naive(attrs.inserted_at) |> NaiveDateTime.truncate(:second),
        updated_at: DateTime.to_naive(attrs[:finished_at] || attrs.inserted_at) |> NaiveDateTime.truncate(:second)
      })

    statuses = weighted(mix, length(devices))
    started = attrs[:started_at] || attrs.inserted_at
    finished = attrs[:finished_at] || DateTime.utc_now()
    span = max(DateTime.diff(finished, started, :second), 1)

    devices
    |> Enum.zip(statuses)
    |> Enum.with_index()
    |> Stream.map(fn {{{device_id, identifier}, status}, index} ->
      device_row(runner.id, device_id, identifier, status, index, started, span, attrs, output)
    end)
    |> Stream.chunk_every(@chunk)
    |> Enum.each(&Repo.insert_all(ScriptRunnerDevice, &1))

    runner
  end

  defp device_row(runner_id, device_id, identifier, kind, index, started, span, attrs, output) do
    now = NaiveDateTime.utc_now(:second)
    at = DateTime.add(started, rem(index * 37, span), :second)
    expired? = attrs[:expired?] == true
    # `kind` is a status, or one of two variants the seed tells apart: a running
    # device the script has already been sent to, and a completed device that
    # printed nothing.
    {status, sent_at} =
      case kind do
        :running_sent -> {:running, at}
        :running -> {:running, nil}
        :completed_empty -> {:completed, at}
        other when other in [:completed, :failed, :timed_out, :abandoned] -> {other, at}
        other -> {other, nil}
      end

    terminal? = status in ScriptRunnerDevice.terminal_statuses()

    text =
      cond do
        expired? -> nil
        kind == :completed -> output.(identifier, index)
        kind == :failed -> failure(index)
        true -> nil
      end

    %{
      script_runner_id: runner_id,
      device_id: device_id,
      status: status,
      output: text,
      started_at: if(status != :pending, do: at),
      sent_at: sent_at,
      finished_at: if(terminal?, do: DateTime.add(at, rem(index, 28) + 1, :second)),
      output_expired_at: if(expired? and status in [:completed, :failed], do: DateTime.add(at, 3, :day)),
      inserted_at: now,
      updated_at: now
    }
  end

  defp failure(index) do
    Enum.at(
      [
        "** (UndefinedFunctionError) function VintageNetQMI.Config.apn/0 is undefined or private",
        "** (MatchError) no match of right hand side value: {:error, :busy}",
        "** (RuntimeError) modem did not answer AT+CGDCONT within 5000ms"
      ],
      rem(index, 3)
    )
  end

  # The statuses for `count` devices in the given proportions, shuffled so the
  # list does not read as blocks.
  defp weighted(mix, count) do
    total = mix |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    {statuses, assigned} =
      Enum.flat_map_reduce(mix, 0, fn {status, weight}, assigned ->
        n = div(count * weight, total)
        {List.duplicate(status, n), assigned + n}
      end)

    # Rounding leaves a few over; they go to the largest share.
    {largest, _weight} = Enum.max_by(mix, &elem(&1, 1))

    Enum.shuffle(statuses ++ List.duplicate(largest, count - assigned))
  end

  def ago(days, hours \\ 0) do
    DateTime.utc_now() |> DateTime.add(-days, :day) |> DateTime.add(-hours, :hour)
  end
end

:rand.seed(:exsss, {20_261_118, 1, 1})

# The root user and NervesTeam org come from the main seeds.
if !Repo.get_by(User, email: "nerveshub@nerves-hub.org") do
  Code.require_file("seeds.exs", __DIR__)
end

user = Repo.get_by!(User, email: "nerveshub@nerves-hub.org")
org = Repo.get_by!(Org, name: "NervesTeam")

product =
  case Repo.get_by(Product, org_id: org.id, name: "gateway") do
    nil -> Fixtures.product_fixture(user, org, %{name: "gateway"})
    product -> product
  end

IO.puts("Product: #{org.name} / #{product.name}")

firmware =
  case Repo.one(from(f in Firmware, where: f.product_id == ^product.id, limit: 1)) do
    nil ->
      org_key = Fixtures.org_key_fixture(org, user)
      Fixtures.firmware_fixture(org_key, product, %{version: "2.4.1"})

    firmware ->
      firmware
  end

group_names = ["Production · EU", "Production · US", "Field trial", "Staging", "Bench"]

groups =
  Map.new(group_names, fn name ->
    group =
      Repo.get_by(DeploymentGroup, product_id: product.id, name: name) ||
        Fixtures.deployment_group_fixture(firmware, %{name: name, user: user})

    {name, group.id}
  end)

device_count = Repo.aggregate(from(d in Device, where: d.product_id == ^product.id), :count)

if device_count == 0 do
  IO.puts("Inserting #{Seeds.device_total()} devices")
  Seeds.insert_devices(org, product, firmware, groups)
  Seeds.insert_connections(org, product)
else
  IO.puts("Keeping the #{device_count} devices already there")
end

scripts = [
  %{
    name: "Rotate APN",
    language: :elixir,
    text: ~S"""
    apn = "iot.carrier-next.net"

    VintageNet.configure("wwan0", %{
      type: VintageNetQMI,
      vintage_net_qmi: %{
        service_providers: [%{apn: apn}]
      }
    })

    VintageNet.get(["interface", "wwan0", "connection"])
    """
  },
  %{
    name: "Modem diagnostics",
    language: :elixir,
    text: ~S"""
    {:ok, info} = VintageNetQMI.ModemInfo.get("wwan0")
    IO.inspect(info, label: "modem")
    VintageNet.get(["interface", "wwan0", "mobile", "signal_4bars"])
    """
  },
  %{
    name: "Disk usage",
    language: :shell,
    text: "df -h /root /data | tail -n +2"
  }
]

for params <- scripts, is_nil(Repo.get_by(Script, product_id: product.id, name: params.name)) do
  {:ok, _script} = Scripts.create(product, user, params)
end

# Rebuild the runs from scratch, along with any pacer jobs left from last time.
old_ids = Repo.all(from(sr in ScriptRunner, where: sr.product_id == ^product.id, select: sr.id))

Repo.delete_all(
  from(j in "oban_jobs",
    where: j.worker in ["NervesHub.Workers.ScriptRunnerDispatch", "NervesHub.Workers.ScriptRunnerDevice"],
    where: fragment("(? ->> 'script_runner_id')::bigint", j.args) in ^old_ids
  )
)

Repo.delete_all(from(sr in ScriptRunner, where: sr.product_id == ^product.id))

devices =
  from(d in Device,
    where: d.product_id == ^product.id,
    order_by: d.id,
    select: %{id: d.id, identifier: d.identifier, tags: d.tags, deployment_id: d.deployment_id}
  )
  |> Repo.all()

pick = fn filter_fun -> devices |> Enum.filter(filter_fun) |> Enum.map(&{&1.id, &1.identifier}) end
every_tag = fn tags -> pick.(fn d -> Enum.all?(tags, &(&1 in d.tags)) end) end
any_tag = fn tags -> pick.(fn d -> Enum.any?(tags, &(&1 in d.tags)) end) end
in_groups = fn names -> pick.(fn d -> d.deployment_id in Enum.map(names, &groups[&1]) end) end

script_text = fn name -> Enum.find(scripts, &(&1.name == name)) end

apn_output = fn identifier, index ->
  if rem(index, 9) == 0 do
    ~s|:ok\n%{apn: "iot.carrier-next.net", device: "#{identifier}"}\n:internet|
  else
    ":ok\n:internet"
  end
end

modem_output = fn _identifier, index ->
  """
  modem: %{
    manufacturer: "Quectel",
    model: "EG25-G",
    firmware: "EG25GGBR07A08M2G_01.00#{rem(index, 3)}",
    iccid: "8901#{String.pad_leading(Integer.to_string(index), 15, "0")}"
  }
  #{rem(index, 5)}
  """
end

disk_output = fn _identifier, index ->
  used = 20 + rem(index * 13, 75)

  """
  /dev/mmcblk0p3    7.1G  #{Float.round(7.1 * used / 100, 1)}G  #{Float.round(7.1 * (100 - used) / 100, 1)}G  #{used}% /root
  /dev/mmcblk0p4    512M  #{rem(index, 400) + 12}M  #{500 - rem(index, 400)}M  #{div(rem(index, 400) * 100, 512)}% /data
  """
end

ntp_output = fn _identifier, index ->
  ~s|:ok\n["0.pool.ntp.org", "1.pool.ntp.org"] synced in #{rem(index, 900) + 40}ms|
end

log_output = fn _identifier, index -> "Removed #{rem(index, 140) + 3} log files, freed #{rem(index, 60) + 4}M" end

full_mix = [
  completed: 862,
  completed_empty: 20,
  timed_out: 38,
  offline: 46,
  failed: 14,
  unsupported: 16,
  abandoned: 4
]

# 1. A finished run with every outcome. Rerun twice below.
apn_tags = ["production", "cellular"]
apn = script_text.("Rotate APN")

original =
  Seeds.insert_run(
    product,
    user,
    %{
      name: "Rotate cellular APN",
      description: "Moves the fleet off the retiring carrier APN before 1 December.",
      text: apn.text,
      language: :elixir,
      filter_type: :tags,
      filter: %{tags: apn_tags, tag_operator: :and},
      status: :completed,
      inserted_at: Seeds.ago(1, 3),
      started_at: Seeds.ago(1, 3),
      finished_at: Seeds.ago(1, 2)
    },
    every_tag.(apn_tags),
    full_mix,
    apn_output
  )

# 2. A rerun of it, part way through: some done, some in flight, the rest waiting.
running =
  Seeds.insert_run(
    product,
    user,
    %{
      rerun_of_id: original.id,
      name: "Rotate cellular APN copy 1",
      description: "Rerun of “Rotate cellular APN”. Second pass for the devices that timed out.",
      text: apn.text,
      language: :elixir,
      filter_type: :tags,
      filter: %{tags: apn_tags, tag_operator: :and},
      status: :running,
      inserted_at: Seeds.ago(0, 0) |> DateTime.add(-4, :minute),
      started_at: Seeds.ago(0, 0) |> DateTime.add(-4, :minute)
    },
    every_tag.(apn_tags),
    [completed: 360, timed_out: 8, offline: 4, running_sent: 10, running: 10, pending: 608],
    apn_output
  )

# 3. Every device answered.
modem = script_text.("Modem diagnostics")

Seeds.insert_run(
  product,
  user,
  %{
    name: "Collect modem diagnostics",
    description: "Firmware versions on the field trial and staging modems, for the carrier ticket.",
    text: modem.text,
    language: :elixir,
    filter_type: :deployment_groups,
    filter: %{deployment_group_ids: [groups["Field trial"], groups["Staging"]]},
    status: :completed,
    inserted_at: Seeds.ago(2, 6),
    started_at: Seeds.ago(2, 6),
    finished_at: Seeds.ago(2, 5)
  },
  in_groups.(["Field trial", "Staging"]),
  [completed: 1],
  modem_output
)

# 4. Typed identifiers, two of which matched nothing, on mostly offline bench units.
bench = pick.(fn d -> "bench" in d.tags end) |> Enum.take(500)

Seeds.insert_run(
  product,
  user,
  %{
    name: "Reboot stuck bench units",
    description: "Bench rack B lost power overnight. Kicks the units that came back without networking.",
    text: "Nerves.Runtime.reboot()",
    language: :elixir,
    filter_type: :identifiers,
    filter: %{identifiers: Enum.map(bench, &elem(&1, 1)) ++ ["gw-9z00aa", "gw-0a41f"]},
    status: :completed,
    inserted_at: Seeds.ago(3, 1),
    started_at: Seeds.ago(3, 1),
    finished_at: Seeds.ago(3, 0)
  },
  bench,
  [completed_empty: 310, offline: 160, timed_out: 22, abandoned: 8],
  fn _identifier, _index -> "" end
)

# 5. The whole fleet, any tag, old enough that its output has been removed.
disk = script_text.("Disk usage")
fleet_tags = ["production", "staging", "bench"]

Seeds.insert_run(
  product,
  user,
  %{
    name: "Full fleet disk check",
    description: "Quarterly check for devices close to filling /data.",
    text: disk.text,
    language: :shell,
    filter_type: :tags,
    filter: %{tags: fleet_tags, tag_operator: :or},
    status: :completed,
    inserted_at: Seeds.ago(12, 2),
    started_at: Seeds.ago(12, 2),
    finished_at: Seeds.ago(12, 0),
    expired?: true
  },
  any_tag.(fleet_tags),
  full_mix,
  disk_output
)

# 6. Created but not started yet.
pending =
  Seeds.insert_run(
    product,
    user,
    %{
      name: "Disk usage on beta devices",
      description: "Checking the beta image's log rotation before it goes to production.",
      text: disk.text,
      language: :shell,
      filter_type: :tags,
      filter: %{tags: ["beta"], tag_operator: :or},
      status: :pending,
      inserted_at: DateTime.utc_now() |> DateTime.add(-20, :second)
    },
    any_tag.(["beta"]),
    [pending: 1],
    disk_output
  )

# 7. One deployment group, with a lot of timeouts.
Seeds.insert_run(
  product,
  user,
  %{
    name: "Update NTP servers",
    description: "US devices drift after the pool change. Points them at the new servers.",
    text: ~s|NervesTime.set_ntp_servers(["0.pool.ntp.org", "1.pool.ntp.org"])|,
    language: :elixir,
    filter_type: :deployment_groups,
    filter: %{deployment_group_ids: [groups["Production · US"]]},
    status: :completed,
    inserted_at: Seeds.ago(5, 4),
    started_at: Seeds.ago(5, 4),
    finished_at: Seeds.ago(5, 3)
  },
  in_groups.(["Production · US"]),
  [completed: 70, timed_out: 22, offline: 6, failed: 2],
  ntp_output
)

# 8. Just started.
staging = pick.(fn d -> "staging" in d.tags end) |> Enum.take(1_200)

clear =
  Seeds.insert_run(
    product,
    user,
    %{
      name: "Clear log partition",
      description: "Staging devices filled /data with debug logs from build 2.5.0-rc1.",
      text: ~s{File.rm_rf!("/data/logs")\nFile.mkdir_p!("/data/logs")},
      language: :elixir,
      filter_type: :identifiers,
      filter: %{identifiers: Enum.map(staging, &elem(&1, 1))},
      status: :running,
      inserted_at: DateTime.utc_now() |> DateTime.add(-50, :second),
      started_at: DateTime.utc_now() |> DateTime.add(-45, :second)
    },
    staging,
    [completed: 50, offline: 4, running_sent: 20, running: 20, pending: 906],
    log_output
  )

# 9. Many failures, rerun once.
export =
  Seeds.insert_run(
    product,
    user,
    %{
      name: "Export modem config",
      description: "Snapshot of the EU modem config before the firmware 2.5 rollout.",
      text: modem.text,
      language: :elixir,
      filter_type: :deployment_groups,
      filter: %{deployment_group_ids: [groups["Production · EU"]]},
      status: :completed,
      inserted_at: Seeds.ago(8, 2),
      started_at: Seeds.ago(8, 2),
      finished_at: Seeds.ago(8, 1)
    },
    in_groups.(["Production · EU"]),
    [completed: 55, failed: 30, timed_out: 10, offline: 5],
    modem_output
  )

Seeds.insert_run(
  product,
  user,
  %{
    rerun_of_id: export.id,
    name: "Export modem config copy 1",
    description: "Rerun of “Export modem config”, after fixing the config path.",
    text: modem.text,
    language: :elixir,
    filter_type: :deployment_groups,
    filter: %{deployment_group_ids: [groups["Production · EU"]]},
    status: :completed,
    inserted_at: Seeds.ago(7, 5),
    started_at: Seeds.ago(7, 5),
    finished_at: Seeds.ago(7, 4)
  },
  in_groups.(["Production · EU"]),
  [completed: 93, timed_out: 4, offline: 3],
  modem_output
)

# Hold the unfinished runs still. See the note at the top.
for runner <- [running, pending, clear] do
  {:ok, _job} =
    %{script_runner_id: runner.id}
    |> ScriptRunnerDispatch.new(scheduled_at: DateTime.add(DateTime.utc_now(), 365, :day))
    |> Oban.insert()
end

for runner <- Repo.all(from(sr in ScriptRunner, where: sr.product_id == ^product.id, order_by: sr.inserted_at)) do
  IO.puts(
    "  #{String.pad_trailing(runner.name, 30)} #{String.pad_trailing(to_string(runner.status), 10)} #{runner.device_count} devices"
  )
end

IO.puts("\nOpen http://localhost:4000/org/#{org.name}/#{product.name}/scripts/runs")
