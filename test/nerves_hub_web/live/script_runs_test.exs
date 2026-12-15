defmodule NervesHubWeb.Live.ScriptRunsTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  import Ecto.Query, only: [where: 3]

  alias NervesHub.Accounts.OrgUser
  alias NervesHub.Accounts.User
  alias NervesHub.Devices
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.Repo
  alias NervesHub.ScriptRunners
  alias NervesHub.ScriptRunners.ScriptRunner
  alias NervesHub.ScriptRunners.ScriptRunnerDevice
  alias NervesHub.Workers.ExpireScriptRunnerOutput

  setup %{user: user, org: org} = context do
    product = Fixtures.product_fixture(user, org, %{name: "Amazing"})
    org_key = Fixtures.org_key_fixture(org, user)
    firmware = Fixtures.firmware_fixture(org_key, product)

    Map.merge(context, %{product: product, firmware: firmware})
  end

  defp create_run(ctx, opts) do
    tag = Keyword.get(opts, :tag, "run-#{System.unique_integer([:positive])}")
    text = Keyword.get(opts, :text, "IO.puts(:hi)")
    name = Keyword.get(opts, :name, "Run #{System.unique_integer([:positive])}")

    for _ <- 1..Keyword.get(opts, :devices, 1) do
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: [tag]})
    end

    {:ok, run, []} =
      ScriptRunners.create(ctx.product, ctx.user, %{
        name: name,
        description: Keyword.get(opts, :description, "A test run"),
        text: text,
        filter_type: Keyword.get(opts, :filter_type, :tags),
        filter: Keyword.get(opts, :filter, %{tags: [tag], tag_operator: :or})
      })

    run
  end

  defp runs_path(ctx), do: "/org/#{ctx.org.name}/#{ctx.product.name}/scripts/runs"

  # A run's device rows in identifier order.
  defp device_results(run) do
    ScriptRunnerDevice
    |> where([srd], srd.script_runner_id == ^run.id)
    |> Repo.all()
    |> Repo.preload(:device)
    |> Enum.sort_by(& &1.device.identifier)
  end

  defp all_by_product(product) do
    ScriptRunner
    |> where([sr], sr.product_id == ^product.id)
    |> Repo.all()
  end

  describe "tabs" do
    test "the scripts page offers both tabs", ctx do
      ctx.conn
      |> visit("/org/#{ctx.org.name}/#{ctx.product.name}/scripts")
      |> within("#header + div", fn session ->
        session
        |> assert_has("a", text: "Support Scripts")
        |> assert_has("a", text: "Script Runs")
      end)
    end

    test "the runs tab is reachable from the scripts tab", ctx do
      ctx.conn
      |> visit("/org/#{ctx.org.name}/#{ctx.product.name}/scripts")
      |> within("#header + div", &click_link(&1, "Script Runs"))
      |> assert_path(runs_path(ctx))
      |> assert_has("h1", text: "All Script Runs")
    end

    test "the scripts tab is reachable from the runs tab", ctx do
      ctx.conn
      |> visit(runs_path(ctx))
      |> within("#header + div", &click_link(&1, "Support Scripts"))
      |> assert_path("/org/#{ctx.org.name}/#{ctx.product.name}/scripts")
      |> assert_has("h1", text: "All Support Scripts")
    end
  end

  describe "list" do
    test "shows a message when there are no runs", ctx do
      ctx.conn
      |> visit(runs_path(ctx))
      |> assert_has("span", text: "#{ctx.product.name} doesn’t have any Script Runs")
    end

    test "shows a run with its name, status, device count and filter type", ctx do
      _run = create_run(ctx, name: "Check uptime", text: "System.cmd(\"uptime\", [])", devices: 3)

      ctx.conn
      |> visit(runs_path(ctx))
      |> assert_has("td", text: "Check uptime")
      |> assert_has("td", text: "Pending")
      |> assert_has("td", text: "0 / 3")
      |> assert_has("td", text: "3 devices")
      |> assert_has("td", text: "Tags")
    end

    test "does not show the script's code, which belongs on the run's own page", ctx do
      _run = create_run(ctx, name: "Check uptime", text: "System.cmd(\"uptime\", [])")

      ctx.conn
      |> visit(runs_path(ctx))
      |> refute_has("td", text: "System.cmd(\"uptime\", [])")
    end

    test "does not show another product's runs", ctx do
      other_product = Fixtures.product_fixture(ctx.user, ctx.org, %{name: "Other"})
      other_key = Fixtures.org_key_fixture(ctx.org, ctx.user)
      other_firmware = Fixtures.firmware_fixture(other_key, other_product)

      Fixtures.device_fixture(ctx.org, other_product, other_firmware, %{tags: ["theirs"]})

      {:ok, _their_run, []} =
        ScriptRunners.create(other_product, ctx.user, %{
          description: "A test run",
          name: "THEIR RUN",
          text: "THEIR SCRIPT",
          filter_type: :tags,
          filter: %{tags: ["theirs"], tag_operator: :or}
        })

      ctx.conn
      |> visit(runs_path(ctx))
      |> refute_has("td", text: "THEIR RUN")
    end

    test "labels the filter type a run was targeted by", ctx do
      device = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware)

      _run =
        create_run(ctx,
          name: "By identifiers",
          filter_type: :identifiers,
          filter: %{identifiers: device.identifier}
        )

      ctx.conn
      |> visit(runs_path(ctx))
      |> assert_has("td", text: "Device identifiers")
    end
  end

  describe "filtering" do
    # The search box has no label, so it's driven by its change event.
    test "search filters runs by name", ctx do
      _uptime = create_run(ctx, name: "Check uptime")
      _reboot = create_run(ctx, name: "Reboot everything")

      {:ok, view, html} = live(ctx.conn, runs_path(ctx))

      assert html =~ "Check uptime"
      assert html =~ "Reboot everything"

      filtered = render_change(view, "update-filters", %{"search" => "Reboot"})

      assert filtered =~ "Reboot everything"
      refute filtered =~ "Check uptime"
    end

    test "search does not reach the script contents", ctx do
      _uptime = create_run(ctx, name: "Check uptime", text: "System.cmd(\"uptime\", [])")

      {:ok, view, _html} = live(ctx.conn, runs_path(ctx))

      assert render_change(view, "update-filters", %{"search" => "System.cmd"}) =~
               "No runs match these filters."
    end

    test "clicking a column sorts by it, and clicking it again reverses it", ctx do
      _bravo = create_run(ctx, name: "Bravo run")
      _alpha = create_run(ctx, name: "Alpha run")

      {:ok, view, _html} = live(ctx.conn, runs_path(ctx))

      ascending = render_click(view, "sort", %{"sort" => "name"})
      assert position(ascending, "Alpha run") < position(ascending, "Bravo run")

      descending = render_click(view, "sort", %{"sort" => "name"})
      assert position(descending, "Bravo run") < position(descending, "Alpha run")
    end

    test "a newly clicked column starts ascending", ctx do
      _small = create_run(ctx, name: "Small run", devices: 1)
      _large = create_run(ctx, name: "Large run", devices: 3)

      {:ok, view, _html} = live(ctx.conn, runs_path(ctx))

      # Name descending first, so no direction carries over.
      _ = render_click(view, "sort", %{"sort" => "name"})
      _ = render_click(view, "sort", %{"sort" => "name"})

      by_devices = render_click(view, "sort", %{"sort" => "device_count"})
      assert position(by_devices, "Small run") < position(by_devices, "Large run")
    end

    test "shows a filter-specific message when nothing matches", ctx do
      _run = create_run(ctx, name: "Say hi")

      {:ok, view, _html} = live(ctx.conn, runs_path(ctx))

      assert render_change(view, "update-filters", %{"search" => "nothing-matches-this"}) =~
               "No runs match these filters."
    end
  end

  describe "run a script button" do
    test "leads to the new run page", ctx do
      ctx.conn
      |> visit(runs_path(ctx))
      |> click_link("a[aria-label='Run a script on many devices']", "Run a script")
      |> assert_path("#{runs_path(ctx)}/new")
      |> assert_has("h1", text: "Run a Script")
    end
  end

  describe "the new run form" do
    defp new_path(ctx), do: "#{runs_path(ctx)}/new"

    test "offers the general and targeting sections", ctx do
      ctx.conn
      |> visit(new_path(ctx))
      |> assert_has("#script-section h2", text: "Script")
      |> assert_has("#devices-section h2", text: "Devices")
      |> assert_has("#targeting", text: "Targeting")
      |> assert_has("#run-script[disabled]", text: "Run script")
    end

    test "the targeting fields follow the chosen filter type", ctx do
      {:ok, view, html} = live(ctx.conn, new_path(ctx))

      # Nothing chosen yet, so no filter inputs.
      assert html =~ "Pick one to choose which devices this runs on."

      # Filter type labels are also field labels, so inputs are found by name.
      tags = render_change(view, "validate", %{"script_runner" => %{"filter_type" => "tags"}})

      assert tags =~ "script_runner[filter][tags]"
      assert tags =~ "script_runner[filter][tag_operator]"
      refute tags =~ "script_runner[filter][identifiers]"

      identifiers = render_change(view, "validate", %{"script_runner" => %{"filter_type" => "identifiers"}})

      assert identifiers =~ "script_runner[filter][identifiers]"
      refute identifiers =~ "script_runner[filter][tag_operator]"

      groups = render_change(view, "validate", %{"script_runner" => %{"filter_type" => "deployment_groups"}})

      # No deployment groups in this product.
      assert groups =~ ~s(id="no-deployment-groups")
      refute groups =~ "script_runner[filter][tags]"
    end

    test "starts a run against tagged devices", ctx do
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["cellular"]})

      ctx.conn
      |> visit(new_path(ctx))
      |> fill_in_script("Reboot the cellular fleet", "Nerves.Runtime.reboot()")
      |> choose_filter_type("tags", "Tags")
      |> fill_in("Device tags", with: "cellular")
      |> choose("Devices with any tag", exact: false)
      |> assert_has("#run-script", text: "Run on 1 device")
      |> submit()
      |> assert_path(runs_path(ctx))
      |> assert_has("td", text: "Reboot the cellular fleet")
    end

    test "the script picker offers only this product's scripts, and starting blank", ctx do
      other_product = Fixtures.product_fixture(ctx.user, ctx.org, %{name: "Somewhere else"})

      Fixtures.support_script_fixture(ctx.product, ctx.user, %{name: "Reboot device"})
      Fixtures.support_script_fixture(other_product, ctx.user, %{name: "Another product's script"})

      ctx.conn
      |> visit(new_path(ctx))
      |> within("#copy-from-script", fn session ->
        session
        |> assert_has("option", text: "Choose")
        |> assert_has("option", text: "Reboot device")
        |> refute_has("option", text: "Another product's script")
      end)
    end

    # Device tags come from the server as the operator types.
    test "the device tags input searches rather than shipping every tag", ctx do
      for tag <- ~w(cellular cell-backup production) do
        Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: [tag]})
      end

      {:ok, view, html} = live(ctx.conn, new_path(ctx))

      # Not in the markup...
      refute html =~ "cell-backup"

      html = render_change(view, "validate", %{"script_runner" => %{"filter_type" => "tags"}})

      refute html =~ "cell-backup"
      assert html =~ ~s(data-tag-search="search-device-tags")

      # ...but in the hook's reply, closest first ("cell-backup" is slightly closer
      # to "cell" than "cellular").
      render_hook(view, "search-device-tags", %{"query" => "cell"})

      assert_reply(view, %{tags: ["cell-backup", "cellular"]})
    end

    test "searching device tags with nothing typed returns nothing", ctx do
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["cellular"]})

      {:ok, view, _html} = live(ctx.conn, new_path(ctx))

      render_hook(view, "search-device-tags", %{"query" => ""})

      assert_reply(view, %{tags: []})
    end

    test "copying a support script fills in its code and name", ctx do
      Fixtures.support_script_fixture(ctx.product, ctx.user, %{
        name: "Reboot device",
        text: "Nerves.Runtime.reboot()"
      })

      ctx.conn
      |> visit(new_path(ctx))
      |> copy_script("Reboot device")
      |> assert_has("textarea#script_runner_text", text: "Nerves.Runtime.reboot()")
      |> assert_has("input#script_runner_name[value='Reboot device']")
    end

    test "copying a support script keeps a name the run already has", ctx do
      Fixtures.support_script_fixture(ctx.product, ctx.user, %{
        name: "Reboot device",
        text: "Nerves.Runtime.reboot()"
      })

      ctx.conn
      |> visit(new_path(ctx))
      |> fill_in("Name", with: "Reboot the cellular fleet")
      |> copy_script("Reboot device")
      |> assert_has("textarea#script_runner_text", text: "Nerves.Runtime.reboot()")
      |> assert_has("input#script_runner_name[value='Reboot the cellular fleet']")
    end

    test "a filter matching no device is reported rather than started", ctx do
      {:ok, view, _html} = live(ctx.conn, new_path(ctx))

      submitted =
        render_submit(view, "create-run", %{
          "script_runner" => %{
            "name" => "Nobody home",
            "description" => "A test run",
            "text" => "IO.puts(:hi)",
            "filter_type" => "tags",
            "filter" => %{"tags" => "nobody-has-this", "tag_operator" => "or"}
          }
        })

      assert submitted =~ "No devices matched the filter"
    end

    test "a tags run without an operator is rejected", ctx do
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["cellular"]})

      {:ok, view, _html} = live(ctx.conn, new_path(ctx))

      submitted =
        render_submit(view, "create-run", %{
          "script_runner" => %{
            "name" => "No operator",
            "description" => "A test run",
            "text" => "IO.puts(:hi)",
            "filter_type" => "tags",
            "filter" => %{"tags" => "cellular"}
          }
        })

      assert submitted =~ "choose whether devices need every tag or any tag"
    end

    # Only a rerun may set it; a submitted id could name another product's run.
    test "a submitted rerun_of_id is ignored", ctx do
      other = create_run(ctx, name: "Someone else's")
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["forged"]})

      {:ok, view, _html} = live(ctx.conn, new_path(ctx))

      render_submit(view, "create-run", %{
        "script_runner" => %{
          "name" => "Forged",
          "description" => "A test run",
          "text" => "IO.puts(:hi)",
          "filter_type" => "tags",
          "filter" => %{"tags" => "forged", "tag_operator" => "or"},
          "rerun_of_id" => to_string(other.id)
        }
      })

      assert %ScriptRunner{rerun_of_id: nil} = Repo.get_by!(ScriptRunner, name: "Forged")
    end
  end

  describe "identifiers from a CSV" do
    @describetag :tmp_dir

    defp choose_identifiers(session) do
      choose_filter_type(session, "identifiers", "Device identifiers")
    end

    defp choose_csv(session) do
      click_button(session, "#identifier-source-csv", "Upload a CSV")
    end

    defp csv(tmp_dir, name, contents) do
      path = Path.join(tmp_dir, name)
      :ok = File.write(path, contents)
      path
    end

    test "typing and uploading are alternatives, never both at once", ctx do
      session =
        ctx.conn
        |> visit(new_path(ctx))
        |> choose_identifiers()

      # Typing is the default.
      assert_has(session, "textarea#script_runner_filter_0_identifiers")

      session
      |> choose_csv()
      |> refute_has("textarea#script_runner_filter_0_identifiers")
      |> assert_has("label", text: "Choose a CSV file")
    end

    test "starts a run against the identifiers in the file", %{tmp_dir: tmp_dir} = ctx do
      device = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware)
      path = csv(tmp_dir, "devices.csv", "identifier\n#{device.identifier}\n")

      ctx.conn
      |> visit(new_path(ctx))
      |> fill_in_script("Reboot the listed devices", "Nerves.Runtime.reboot()")
      |> choose_identifiers()
      |> choose_csv()
      |> upload("Choose a CSV file", path)
      |> assert_has("#csv-summary", text: "devices.csv - 1 identifier")
      |> submit()
      |> assert_path(runs_path(ctx))
      |> assert_has("td", text: "Reboot the listed devices")
    end

    test "a CSV with the wrong header is rejected", %{tmp_dir: tmp_dir} = ctx do
      path = csv(tmp_dir, "bad_header.csv", "device_id\nsome-device\n")

      ctx.conn
      |> visit(new_path(ctx))
      |> choose_identifiers()
      |> choose_csv()
      |> upload("Choose a CSV file", path)
      |> assert_has("div", text: "CSV must have a single 'identifier' column header")
    end

    test "a CSV with only a header is rejected", %{tmp_dir: tmp_dir} = ctx do
      path = csv(tmp_dir, "empty.csv", "identifier\n")

      ctx.conn
      |> visit(new_path(ctx))
      |> choose_identifiers()
      |> choose_csv()
      |> upload("Choose a CSV file", path)
      |> assert_has("div", text: "CSV contained no identifier values")
    end

    test "a CSV with more identifiers than a run allows is rejected", %{tmp_dir: tmp_dir} = ctx do
      ids = Enum.map_join(1..(ScriptRunner.max_identifiers() + 1), "\n", &"d-#{&1}")
      path = csv(tmp_dir, "too_many.csv", "identifier\n#{ids}\n")

      ctx.conn
      |> visit(new_path(ctx))
      |> choose_identifiers()
      |> choose_csv()
      |> upload("Choose a CSV file", path)
      |> assert_has("div", text: "CSV has more than 20,000 identifiers")
      |> refute_has("#csv-summary")
    end

    # PhoenixTest's `upload/3` raises on a too-large file before the LiveView sees
    # it, so this uploads with `Phoenix.LiveViewTest` directly.
    test "a CSV over the size limit is rejected and can be replaced", %{tmp_dir: tmp_dir} = ctx do
      device = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware)
      small = csv(tmp_dir, "small.csv", "identifier\n#{device.identifier}\n")

      ctx.conn
      |> visit(new_path(ctx))
      |> choose_identifiers()
      |> choose_csv()
      |> unwrap(fn view ->
        big =
          file_input(view, "#new-script-run-form", :identifiers_csv, [
            %{name: "big.csv", content: String.duplicate("x", 2_000_001), type: "text/csv"}
          ])

        assert {:error, [[_ref, :too_large]]} = render_upload(big, "big.csv")
        view |> form("#new-script-run-form") |> render_change()
      end)
      |> assert_has("div", text: "CSV must be under 2 MB")
      |> upload("Choose a CSV file", small)
      |> assert_has("#csv-summary", text: "small.csv")
    end

    test "typed identifiers over the limit are an error on the filter", ctx do
      ids = Enum.map_join(1..(ScriptRunner.max_identifiers() + 1), "\n", &"d-#{&1}")

      ctx.conn
      |> visit(new_path(ctx))
      |> fill_in_script("Too many", "IO.puts(:hi)")
      |> choose_identifiers()
      |> fill_in("textarea#script_runner_filter_0_identifiers", "Device identifiers", with: ids)
      |> submit()
      |> assert_has("p", text: "at most 20000 device identifiers")
      |> assert_path(new_path(ctx))
    end

    # Flashes live in the 4KB session cookie, so not every identifier is listed.
    test "a few unmatched identifiers are each named", ctx do
      device = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware)

      ctx.conn
      |> visit(new_path(ctx))
      |> fill_in_script("A couple of ghosts", "IO.puts(:hi)")
      |> choose_identifiers()
      |> fill_in("textarea#script_runner_filter_0_identifiers", "Device identifiers",
        with: "#{device.identifier}\nghost-one\nghost-two"
      )
      |> submit()
      |> assert_has("div", text: "2 identifiers matched no device: ghost-one, ghost-two")
      |> refute_has("div", text: "ghost-two and")
    end

    test "unmatched identifiers are counted rather than all named", %{tmp_dir: tmp_dir} = ctx do
      device = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware)
      ghosts = Enum.map_join(1..50, "\n", &"ghost-device-#{&1}")
      path = csv(tmp_dir, "mostly_ghosts.csv", "identifier\n#{device.identifier}\n#{ghosts}\n")

      session =
        ctx.conn
        |> visit(new_path(ctx))
        |> fill_in_script("Mostly ghosts", "IO.puts(:hi)")
        |> choose_identifiers()
        |> choose_csv()
        |> upload("Choose a CSV file", path)
        |> submit()
        |> assert_has("div", text: "50 identifiers matched no device")
        |> assert_has("div", text: "and 40 more")

      # The 11th onward are counted, not listed.
      refute_has(session, "div", text: "ghost-device-50")
    end
  end

  describe "the run page" do
    defp run_path(ctx, run), do: "#{runs_path(ctx)}/#{run.id}"

    test "a run's row links to its page", ctx do
      run = create_run(ctx, name: "Reboot everything")

      ctx.conn
      |> visit(runs_path(ctx))
      |> click_link("Reboot everything")
      |> assert_path(run_path(ctx, run))
      |> assert_has("h1", text: "Reboot everything")
    end

    test "shows the name, the code and the filter choice", ctx do
      run = create_run(ctx, name: "Reboot the cellular fleet", text: "Nerves.Runtime.reboot()", tag: "cellular")

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("h1", text: "Reboot the cellular fleet")
      |> assert_has("pre", text: "Nerves.Runtime.reboot()")
      |> assert_has("#targeted-tags", text: "cellular")
      |> assert_has("#run-facts dt", text: "Matches devices with")
      |> assert_has("#run-facts dd", text: "any tag")
    end

    test "shows how the identifier filter chose its devices", ctx do
      device = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware)

      {:ok, run, _unmatched} =
        ScriptRunners.create(ctx.product, ctx.user, %{
          description: "A test run",
          name: "By identifier",
          text: "IO.puts(:hi)",
          filter_type: :identifiers,
          filter: %{identifiers: [device.identifier]}
        })

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("#run-facts dd", text: "Device identifiers")
      |> assert_has("#run-facts dd", text: "1 named")
    end

    test "names the deployment groups a run targeted and links to each", ctx do
      deployment_group = Fixtures.deployment_group_fixture(ctx.firmware, %{name: "Cellular fleet", user: ctx.user})

      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{deployment_id: deployment_group.id})

      {:ok, run, _unmatched} =
        ScriptRunners.create(ctx.product, ctx.user, %{
          description: "A test run",
          name: "By deployment group",
          text: "IO.puts(:hi)",
          filter_type: :deployment_groups,
          filter: %{deployment_group_ids: [deployment_group.id]}
        })

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("#run-facts dd", text: "Deployment groups")
      |> assert_has(
        ~s|a[href="/org/#{ctx.org.name}/#{ctx.product.name}/deployment_groups/Cellular%20fleet"][target="_blank"]|,
        text: "Cellular fleet"
      )
    end

    test "a deployment group deleted since the run falls back to the count", ctx do
      deployment_group = Fixtures.deployment_group_fixture(ctx.firmware, %{name: "Gone fleet", user: ctx.user})

      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{deployment_id: deployment_group.id})

      {:ok, run, _unmatched} =
        ScriptRunners.create(ctx.product, ctx.user, %{
          description: "A test run",
          name: "By deployment group",
          text: "IO.puts(:hi)",
          filter_type: :deployment_groups,
          filter: %{deployment_group_ids: [deployment_group.id]}
        })

      {:ok, _deleted} = ManagedDeployments.delete_deployment_group(deployment_group)

      ctx.conn
      |> visit(run_path(ctx, run))
      |> refute_has("a", text: "Gone fleet")
      |> assert_has("#run-facts dd", text: "1 selected")
    end

    test "lists the run's devices", ctx do
      run = create_run(ctx, devices: 3)

      session = visit(ctx.conn, run_path(ctx, run))

      for result <- device_results(run) do
        assert_has(session, "td", text: result.device.identifier)
      end
    end

    test "searching narrows the devices to a matching identifier", ctx do
      run = create_run(ctx, tag: "searchable", devices: 2)
      [first, second] = device_results(run)

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      filtered = render_change(view, "update-filters", %{"identifier" => first.device.identifier})

      assert filtered =~ first.device.identifier
      refute filtered =~ second.device.identifier
    end

    test "a search matching no device says so", ctx do
      run = create_run(ctx, [])

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      assert render_change(view, "update-filters", %{"identifier" => "nothing-matches-this"}) =~
               "No devices match the current filters."
    end

    test "the device count follows the filters", ctx do
      run = create_run(ctx, tag: "counted", devices: 3)
      [first | _rest] = device_results(run)

      1 = ScriptRunners.record_device_result(run.id, first.device_id, :completed, ":ok")

      # Set to a value the rows don't add up to, to catch counts taken from it.
      {:ok, _run} = Repo.update(Ecto.Changeset.change(run, device_count: 99))

      {:ok, view, html} = live(ctx.conn, run_path(ctx, run))

      # All three rows, not the run's 99.
      assert text_of(html, "#device-results-count") == "3 of 3 devices"

      # One is completed, so the count follows the filter.
      filtered = render_change(view, "update-filters", %{"status" => "completed"})

      assert text_of(filtered, "#device-results-count") == "1 of 1 completed"
    end

    test "the progress count shows what has an outcome over the total", ctx do
      run = create_run(ctx, tag: "progressing", devices: 3)
      [first, second, _third] = device_results(run)

      {:ok, view, html} = live(ctx.conn, run_path(ctx, run))

      # Nothing finished yet, but all three are counted.
      assert finished(html) == "0 / 3"

      # A timeout counts as finished.
      1 = ScriptRunners.record_device_result(run.id, first.device_id, :completed, ":ok")
      1 = ScriptRunners.record_device_result(run.id, second.device_id, :timed_out, nil)

      :ok =
        ScriptRunners.broadcast_progress(run.id, :device_finished, %{device_id: first.device_id, status: :completed})

      assert finished(render(view)) == "2 / 3"
    end

    test "the progress count reaches the total when every device is done", ctx do
      run = create_run(ctx, tag: "all-done", devices: 2)

      for result <- device_results(run) do
        1 = ScriptRunners.record_device_result(run.id, result.device_id, :completed, ":ok")
      end

      {:ok, _view, html} = live(ctx.conn, run_path(ctx, run))

      assert finished(html) == "2 / 2"
    end

    # No chip for a status no device has.
    test "the status chips offer only the statuses the run's devices have", ctx do
      run = create_run(ctx, tag: "chips", devices: 3)
      [first, second, _third] = device_results(run)

      1 = ScriptRunners.record_device_result(run.id, first.device_id, :completed, ":ok")
      1 = ScriptRunners.record_device_result(run.id, second.device_id, :timed_out, nil)

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("#status-all", text: "All")
      |> assert_has("#status-all", text: "3")
      |> assert_has("#status-completed", text: "Completed")
      |> assert_has("#status-timed_out[data-tone='warning']", text: "Timed out")
      |> assert_has("#status-pending", text: "Pending")
      |> refute_has("#status-offline")
      |> refute_has("#status-abandoned")
    end

    test "choosing a status chip narrows the devices to it", ctx do
      run = create_run(ctx, tag: "chip-filter", devices: 2)
      [first, second] = device_results(run)

      1 = ScriptRunners.record_device_result(run.id, first.device_id, :timed_out, nil)

      ctx.conn
      |> visit(run_path(ctx, run))
      |> choose("Timed out", exact: false)
      |> assert_has("#status-timed_out[data-selected='true']")
      |> assert_has("#device-results td", text: first.device.identifier)
      |> refute_has("#device-results td", text: second.device.identifier)
      |> assert_has("#device-results-count", text: "1 of 1 timed out")
    end

    test "filtering by status narrows the devices to that status", ctx do
      run = create_run(ctx, tag: "by-status", devices: 2)
      [first, second] = device_results(run)

      1 = ScriptRunners.record_device_result(run.id, first.device_id, :completed, ":ok")
      1 = ScriptRunners.record_device_result(run.id, second.device_id, :failed, "boom")

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      completed = table(render_change(view, "update-filters", %{"status" => "completed"}))

      assert completed =~ first.device.identifier
      refute completed =~ second.device.identifier

      failed = table(render_change(view, "update-filters", %{"status" => "failed"}))

      assert failed =~ second.device.identifier
      refute failed =~ first.device.identifier
    end

    test "the status filter combines with the identifier search", ctx do
      run = create_run(ctx, tag: "combined", devices: 2)
      [first, second] = device_results(run)

      1 = ScriptRunners.record_device_result(run.id, first.device_id, :completed, ":ok")
      1 = ScriptRunners.record_device_result(run.id, second.device_id, :failed, "boom")

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      # Both identifiers start "device-", so only the status separates them.
      both = table(render_change(view, "update-filters", %{"identifier" => "device-"}))

      assert both =~ first.device.identifier
      assert both =~ second.device.identifier

      narrowed =
        table(render_change(view, "update-filters", %{"identifier" => "device-", "status" => "completed"}))

      assert narrowed =~ first.device.identifier
      refute narrowed =~ second.device.identifier
    end

    test "the run's finished time arrives without a reload", ctx do
      {:ok, run} = ctx |> create_run(tag: "finishing") |> ScriptRunners.mark_running()

      {:ok, view, html} = live(ctx.conn, run_path(ctx, run))

      # Not shown until the run is done.
      assert html =~ "Still running"

      # As the dispatcher does when nothing is unfinished.
      {:ok, _finished} = ScriptRunners.mark_finished(run)
      :ok = ScriptRunners.broadcast_progress(run.id, :finished)

      updated = render(view)

      refute updated =~ "Still running"
      # `local_datetime/1` renders a `<time>` element.
      assert updated =~ "<time "
      # The header status comes from the same reload.
      assert text_of(updated, "#run-status") == "Completed"
    end

    # Bookmarked URLs can carry unknown statuses.
    test "an unrecognised status in the URL is ignored rather than raising", ctx do
      run = create_run(ctx, tag: "stale-bookmark")
      [result] = device_results(run)

      session = visit(ctx.conn, "#{run_path(ctx, run)}?status=not-a-status")

      assert_has(session, "td", text: result.device.identifier)
    end

    test "the devices can be sorted by status", ctx do
      run = create_run(ctx, tag: "sortable", devices: 2)
      [first, second] = device_results(run)

      # One of each, so the two orderings differ.
      1 = ScriptRunners.record_device_result(run.id, first.device_id, :completed, ":ok")
      1 = ScriptRunners.record_device_result(run.id, second.device_id, :timed_out, nil)

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      # Scoped to the table; the counts above also show both statuses.
      ascending = table(render_change(view, "sort", %{"sort" => "status"}))
      assert position(ascending, "Completed") < position(ascending, "Timed out")

      descending = table(render_change(view, "sort", %{"sort" => "status"}))
      assert position(descending, "Timed out") < position(descending, "Completed")
    end

    # Rows show the first line; the full output opens on click.
    test "a device's row previews its output's first line, and opens to the rest", ctx do
      run = create_run(ctx, tag: "with-output")
      [result] = device_results(run)
      1 = ScriptRunners.record_device_result(run.id, result.device_id, :completed, "uptime: 3 days\nload: 0.12")

      {:ok, view, html} = live(ctx.conn, run_path(ctx, run))

      assert text_of(html, "#device-result-#{result.id} button") == "uptime: 3 days"
      refute html =~ "load: 0.12"

      opened = render_click(view, "toggle-output", %{"id" => "#{result.id}"})

      assert text_of(opened, "#device-output-#{result.id}") =~ "load: 0.12"
      assert opened =~ ~s(aria-expanded="true")

      # Clicking the open row closes it.
      refute render_click(view, "toggle-output", %{"id" => "#{result.id}"}) =~ "load: 0.12"
    end

    test "a device opens in a new tab", ctx do
      run = create_run(ctx, tag: "linked")
      [result] = device_results(run)

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has(
        ~s|#device-results a[href="/org/#{ctx.org.name}/#{ctx.product.name}/devices/#{result.device.identifier}"][target="_blank"]|,
        text: result.device.identifier
      )
    end

    # Each status explains its missing output, in the row and when opened.
    test "a device with no output says why", ctx do
      run = create_run(ctx, tag: "no-output", devices: 5)
      [completed, timed_out, offline, unsupported, pending] = device_results(run)

      1 = ScriptRunners.record_device_result(run.id, completed.device_id, :completed, nil)
      1 = ScriptRunners.record_device_result(run.id, timed_out.device_id, :timed_out, nil)
      1 = ScriptRunners.record_device_result(run.id, offline.device_id, :offline, nil)
      1 = ScriptRunners.record_device_result(run.id, unsupported.device_id, :unsupported, nil)

      {:ok, view, html} = live(ctx.conn, run_path(ctx, run))

      for {result, explanation} <- [
            {completed, "Nothing was printed"},
            {timed_out, "No response within 30 seconds"},
            {offline, "Not connected when its turn came, so nothing was sent"},
            {unsupported, "Its client is too old to run scripts"},
            {pending, "Not sent yet"}
          ] do
        assert text_of(html, "#device-result-#{result.id} button") == explanation
      end

      opened = render_click(view, "toggle-output", %{"id" => "#{timed_out.id}"})

      assert text_of(opened, "#device-output-#{timed_out.id}") == "No response within 30 seconds"
    end

    test "a device with no output says so rather than showing an empty block", ctx do
      run = create_run(ctx, tag: "timed-out")
      [result] = device_results(run)
      1 = ScriptRunners.record_device_result(run.id, result.device_id, :timed_out, nil)

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      assert text_of(render_click(view, "toggle-output", %{"id" => "#{result.id}"}), "#device-output-#{result.id}") ==
               "No response within 30 seconds"
    end

    test "a device whose output expired says it was removed", ctx do
      run = create_run(ctx, tag: "expired")
      [result] = device_results(run)
      1 = ScriptRunners.record_device_result(run.id, result.device_id, :completed, "password=hunter2")

      Repo.update_all(where(ScriptRunnerDevice, [srd], srd.id == ^result.id),
        set: [finished_at: DateTime.add(DateTime.utc_now(), -4, :day)]
      )

      :ok = Oban.Testing.perform_job(ExpireScriptRunnerOutput, %{}, repo: Repo)

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      html = render_click(view, "toggle-output", %{"id" => "#{result.id}"})

      assert html =~ "Output was removed after the retention period"
      refute html =~ "hunter2"
      refute html =~ "Nothing was recorded for this device."
    end

    test "the status counts follow a device reporting in", ctx do
      run = create_run(ctx, tag: "live-counts")
      [result] = device_results(run)

      {:ok, view, html} = live(ctx.conn, run_path(ctx, run))

      assert finished(html) == "0 / 1"
      refute html =~ ~s(id="figure-completed")

      # As the device worker does when a device answers.
      1 = ScriptRunners.record_device_result(run.id, result.device_id, :completed, ":ok")

      :ok =
        ScriptRunners.broadcast_progress(run.id, :device_finished, %{device_id: result.device_id, status: :completed})

      updated = render(view)

      assert finished(updated) == "1 / 1"
      assert text_of(updated, "#figure-completed") == "Completed 1"
    end

    # A burst of reports is folded into one recount per interval.
    test "the status counts are recounted at most once an interval", ctx do
      run = create_run(ctx, tag: "throttled-counts", devices: 3)
      [first, second, third] = device_results(run)

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      report = fn result ->
        1 = ScriptRunners.record_device_result(run.id, result.device_id, :completed, ":ok")

        :ok =
          ScriptRunners.broadcast_progress(run.id, :device_finished, %{device_id: result.device_id, status: :completed})
      end

      # The first report after a quiet spell shows at once.
      report.(first)
      assert finished(render(view)) == "1 / 3"

      # The rest wait for the interval.
      report.(second)
      report.(third)
      assert finished(render(view)) == "1 / 3"

      # Sent by hand instead of sleeping: the message the page schedules itself.
      send(view.pid, :refresh_status_counts)
      assert finished(render(view)) == "3 / 3"
    end

    test "another product's run is not reachable", ctx do
      other_product = Fixtures.product_fixture(ctx.user, ctx.org, %{name: "Somewhere else"})
      other_key = Fixtures.org_key_fixture(ctx.org, ctx.user)
      other_firmware = Fixtures.firmware_fixture(other_key, other_product)
      device = Fixtures.device_fixture(ctx.org, other_product, other_firmware, %{tags: ["elsewhere"]})

      {:ok, other_run, []} =
        ScriptRunners.create(other_product, ctx.user, %{
          description: "A test run",
          name: "Not yours",
          text: "IO.puts(:hi)",
          filter_type: :identifiers,
          filter: %{identifiers: [device.identifier]}
        })

      assert_raise Ecto.NoResultsError, fn ->
        visit(ctx.conn, run_path(ctx, other_run))
      end
    end
  end

  describe "rerunning a run" do
    defp complete(run) do
      for result <- device_results(run) do
        1 = ScriptRunners.record_device_result(run.id, result.device_id, :completed, ":ok")
      end

      {:ok, run} = ScriptRunners.mark_finished(run)

      run
    end

    test "a completed run offers a rerun", ctx do
      run = ctx |> create_run(tag: "rerunnable") |> complete()

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("button", text: "Rerun")
    end

    test "a run still going does not offer a rerun", ctx do
      run = create_run(ctx, tag: "still-going")

      ctx.conn
      |> visit(run_path(ctx, run))
      |> refute_has("button", text: "Rerun")
    end

    # Refused on the server too, not just hidden.
    test "a run still going cannot be rerun by sending the event", ctx do
      run = create_run(ctx, tag: "still-going-by-hand")

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      assert render_click(view, "rerun", %{}) =~ "A run can only be rerun once it has finished."
      assert [_only_the_original] = all_by_product(ctx.product)
    end

    test "the modal says a rerun is an entirely new run", ctx do
      run = ctx |> create_run(tag: "explained") |> complete()

      ctx.conn
      |> visit(run_path(ctx, run))
      |> click_button("Rerun")
      |> assert_has("#rerun-modal", text: "entirely new script run with the same settings")
    end

    # The filter is re-resolved, so counts differ once the fleet changes.
    test "the modal compares the tag filter's old count with its new one", ctx do
      run = ctx |> create_run(tag: "growing", devices: 2) |> complete()

      # A third tagged device: a rerun reaches one more.
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["growing"]})

      ctx.conn
      |> visit(run_path(ctx, run))
      |> click_button("Rerun")
      |> assert_has("#rerun-modal", text: "2 devices")
      |> assert_has("#rerun-modal", text: "3 devices")
      |> assert_has("#rerun-modal", text: "1 more than before")
    end

    test "the modal compares the identifier filter's counts and names what no longer matches", ctx do
      [first, second] =
        for _ <- 1..2, do: Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware)

      {:ok, run, []} =
        ScriptRunners.create(ctx.product, ctx.user, %{
          description: "A test run",
          name: "By identifier",
          text: "IO.puts(:hi)",
          filter_type: :identifiers,
          filter: %{identifiers: [first.identifier, second.identifier]}
        })

      run = complete(run)

      {:ok, _deleted} = Devices.delete_device(second)

      ctx.conn
      |> visit(run_path(ctx, run))
      |> click_button("Rerun")
      |> assert_has("#rerun-modal", text: "2 devices")
      |> assert_has("#rerun-modal", text: "1 device")
      |> assert_has("#rerun-modal", text: "1 fewer than before")
      |> assert_has("#rerun-modal", text: "1 of the named identifiers")
    end

    test "the modal names each deployment group with its device count", ctx do
      first_group = Fixtures.deployment_group_fixture(ctx.firmware, %{name: "Alpha fleet", user: ctx.user})
      second_group = Fixtures.deployment_group_fixture(ctx.firmware, %{name: "Beta fleet", user: ctx.user})

      for _ <- 1..2 do
        Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{deployment_id: first_group.id})
      end

      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{deployment_id: second_group.id})

      {:ok, run, []} =
        ScriptRunners.create(ctx.product, ctx.user, %{
          description: "A test run",
          name: "By deployment group",
          text: "IO.puts(:hi)",
          filter_type: :deployment_groups,
          filter: %{deployment_group_ids: [first_group.id, second_group.id]}
        })

      run = complete(run)

      session =
        ctx.conn
        |> visit(run_path(ctx, run))
        |> click_button("Rerun")
        |> assert_has("#rerun-modal", text: "Alpha fleet")
        |> assert_has("#rerun-modal", text: "Beta fleet")

      # Two in one group, one in the other: the run's three.
      assert_has(session, "#rerun-modal", text: "2 devices")
      assert_has(session, "#rerun-modal", text: "1 device")
      assert_has(session, "#rerun-modal", text: "3 devices")
    end

    test "the modal says when a targeted deployment group no longer exists", ctx do
      group = Fixtures.deployment_group_fixture(ctx.firmware, %{name: "Departed fleet", user: ctx.user})

      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{deployment_id: group.id})

      {:ok, run, []} =
        ScriptRunners.create(ctx.product, ctx.user, %{
          description: "A test run",
          name: "By deployment group",
          text: "IO.puts(:hi)",
          filter_type: :deployment_groups,
          filter: %{deployment_group_ids: [group.id]}
        })

      run = complete(run)

      {:ok, _deleted} = ManagedDeployments.delete_deployment_group(group)

      ctx.conn
      |> visit(run_path(ctx, run))
      |> click_button("Rerun")
      |> assert_has("#rerun-modal", text: "Deployment group no longer exists")
    end

    test "confirming creates a new run and leaves the original alone", ctx do
      run = ctx |> create_run(name: "Reboot", tag: "rerun-me") |> complete()

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      render_click(view, "preview-rerun", %{})
      render_click(view, "rerun", %{})

      assert_redirect(view)

      # Told apart by id: both are created in the same second.
      runs = all_by_product(ctx.product)

      assert length(runs) == 2

      original = Enum.find(runs, &(&1.id == run.id))
      newest = Enum.find(runs, &(&1.id != run.id))

      # The original is untouched.
      assert original.status == :completed
      assert original.finished_at

      # The copy has the same settings under a copy name.
      assert newest.name == "Reboot copy 1"
      assert newest.description == "A test run\ncopied from Reboot"
      assert newest.text == run.text
      assert newest.filter_type == run.filter_type
      assert newest.filter.tags == run.filter.tags
      assert newest.filter.tag_operator == run.filter.tag_operator
      assert newest.status == :pending
      assert newest.device_count == run.device_count
      assert newest.rerun_of_id == run.id
    end

    test "a rerun's page links back to the run it came from", ctx do
      original = ctx |> create_run(name: "Reboot", tag: "rerun-link") |> complete()
      {:ok, rerun, []} = ScriptRunners.rerun(ctx.product, ctx.user, original)

      ctx.conn
      |> visit(run_path(ctx, rerun))
      |> assert_has("#rerun-of a[href='#{run_path(ctx, original)}']", text: "Reboot")
    end

    test "a run started from the form does not say it is a rerun", ctx do
      run = create_run(ctx, name: "Reboot")

      ctx.conn
      |> visit(run_path(ctx, run))
      |> refute_has("#rerun-of")
    end

    test "deleting the original leaves the rerun without the link", ctx do
      original = ctx |> create_run(name: "Reboot", tag: "rerun-orphan") |> complete()
      {:ok, rerun, []} = ScriptRunners.rerun(ctx.product, ctx.user, original)

      {:ok, _deleted} = ScriptRunners.delete(original, ctx.user, ctx.product)

      assert Repo.reload!(rerun).rerun_of_id == nil

      ctx.conn
      |> visit(run_path(ctx, rerun))
      |> refute_has("#rerun-of")
      # The description still notes the original.
      |> assert_has("#run-description p", text: "copied from Reboot")
    end

    test "a filter that now matches nothing cannot be rerun", ctx do
      device = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware)

      {:ok, run, []} =
        ScriptRunners.create(ctx.product, ctx.user, %{
          description: "A test run",
          name: "Gone fleet",
          text: "IO.puts(:hi)",
          filter_type: :identifiers,
          filter: %{identifiers: [device.identifier]}
        })

      run = complete(run)

      {:ok, _deleted} = Devices.delete_device(device)

      ctx.conn
      |> visit(run_path(ctx, run))
      |> click_button("Rerun")
      |> assert_has("#rerun-modal", text: "Nothing matches the filter any more")
    end

    test "a viewer is not offered a rerun", ctx do
      run = ctx |> create_run(tag: "read-only") |> complete()

      {1, _} =
        OrgUser
        |> where([ou], ou.org_id == ^ctx.org.id and ou.user_id == ^ctx.user.id)
        |> Repo.update_all(set: [role: :view])

      ctx.conn
      |> visit(run_path(ctx, run))
      |> refute_has("button", text: "Rerun")
    end
  end

  # Each run keeps a device in flight, so many runs could crowd other products.
  describe "the cap on unfinished runs" do
    defp fill_to_cap(ctx) do
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["at-cap"]})

      for i <- 1..ScriptRunners.max_active_runs() do
        {:ok, _run, []} =
          ScriptRunners.create(ctx.product, ctx.user, %{
            name: "Unfinished #{i}",
            description: "A test run",
            text: "IO.puts(:hi)",
            filter_type: :tags,
            filter: %{tags: ["at-cap"], tag_operator: :or}
          })
      end
    end

    test "a new run is refused once the product is at the cap", ctx do
      fill_to_cap(ctx)

      {:ok, view, _html} = live(ctx.conn, "#{runs_path(ctx)}/new")

      submitted =
        render_submit(view, "create-run", %{
          "script_runner" => %{
            "name" => "One too many",
            "description" => "A test run",
            "text" => "IO.puts(:hi)",
            "filter_type" => "tags",
            "filter" => %{"tags" => "at-cap", "tag_operator" => "or"}
          }
        })

      assert submitted =~ "already has 50 runs in progress"
      assert length(all_by_product(ctx.product)) == ScriptRunners.max_active_runs()
    end

    test "a rerun is refused once the product is at the cap", ctx do
      run = ctx |> create_run(tag: "rerun-at-cap") |> complete()
      fill_to_cap(ctx)

      {:ok, view, _html} = live(ctx.conn, "#{runs_path(ctx)}/#{run.id}")

      assert render_click(view, "rerun", %{}) =~ "already has 50 runs in progress"
      assert length(all_by_product(ctx.product)) == ScriptRunners.max_active_runs() + 1
    end
  end

  describe "the description" do
    # Description is required now, but older rows may lack one.
    test "a run with no description says so", ctx do
      run = create_run(ctx, tag: "undescribed")
      {1, _} = Repo.update_all(where(ScriptRunner, [sr], sr.id == ^run.id), set: [description: nil])

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("#run-description span", text: "Description")
      |> assert_has("#run-description p", text: "None")
    end

    test "a description is shown when the run has one", ctx do
      run = create_run(ctx, tag: "described", description: "Checking the modem firmware")

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("#run-description p", text: "Checking the modem firmware")
    end

    test "editing saves the description without a reload", ctx do
      run = create_run(ctx, tag: "editable")

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      render_click(view, "edit-description", %{})

      saved =
        render_submit(view, "save-description", %{"script_runner" => %{"description" => "Turned out to be the antenna"}})

      assert saved =~ "Turned out to be the antenna"
      assert Repo.reload(run).description == "Turned out to be the antenna"
    end

    test "a description over the length limit is refused", ctx do
      run = create_run(ctx, tag: "too-long-edit", description: "Original note")

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      render_click(view, "edit-description", %{})
      too_long = String.duplicate("x", ScriptRunner.max_description_length() + 1)
      refused = render_submit(view, "save-description", %{"script_runner" => %{"description" => too_long}})

      assert refused =~ "should be at most 4000 character(s)"
      assert Repo.reload(run).description == "Original note"
    end

    test "cancelling leaves the description as it was", ctx do
      run = create_run(ctx, tag: "cancelled-edit", description: "Original note")

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      render_click(view, "edit-description", %{})
      cancelled = render_click(view, "cancel-description", %{})

      assert cancelled =~ "Original note"
      assert Repo.reload(run).description == "Original note"
    end

    test "a viewer is not offered the edit control", ctx do
      run = create_run(ctx, tag: "read-only-description")

      {1, _} =
        OrgUser
        |> where([ou], ou.org_id == ^ctx.org.id and ou.user_id == ^ctx.user.id)
        |> Repo.update_all(set: [role: :view])

      ctx.conn
      |> visit(run_path(ctx, run))
      |> refute_has("button[aria-label='Edit the description']")
    end
  end

  describe "deleting a run" do
    test "the run and its device rows go, and the listing no longer shows it", ctx do
      run = create_run(ctx, name: "Delete me", tag: "deletable", devices: 2)

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      render_click(view, "delete-run", %{})

      assert_redirect(view, runs_path(ctx))

      refute Repo.get(ScriptRunner, run.id)

      # Cascaded by the foreign key; checked here since only the UI deletes runs.
      assert Repo.aggregate(where(ScriptRunnerDevice, [srd], srd.script_runner_id == ^run.id), :count) == 0
    end

    test "a viewer is not offered a delete", ctx do
      run = create_run(ctx, tag: "read-only-delete")

      {1, _} =
        OrgUser
        |> where([ou], ou.org_id == ^ctx.org.id and ou.user_id == ^ctx.user.id)
        |> Repo.update_all(set: [role: :view])

      ctx.conn
      |> visit(run_path(ctx, run))
      |> refute_has("button", text: "Delete")
    end
  end

  describe "unique names in the form" do
    test "a name another run already has is rejected with an error on the field", ctx do
      _existing = create_run(ctx, name: "Reboot the fleet", tag: "taken")

      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["cellular"]})

      ctx.conn
      |> visit(new_path(ctx))
      |> fill_in_script("Reboot the fleet", "Nerves.Runtime.reboot()")
      |> choose_filter_type("tags", "Tags")
      |> fill_in("Device tags", with: "cellular")
      |> choose("Devices with any tag", exact: false)
      |> submit()
      |> assert_has("p", text: "has already been used by another run in this product")
    end
  end

  describe "exporting the device results" do
    test "the export button links to the CSV", ctx do
      run = create_run(ctx, tag: "exportable")

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("a", text: "Export")
    end

    test "the CSV holds a row per device with its status, finished time and output", ctx do
      run = create_run(ctx, name: "Reboot the fleet", tag: "csv", devices: 2)
      [first, second] = device_results(run)

      1 = ScriptRunners.record_device_result(run.id, first.device_id, :completed, "uptime: 3 days")
      1 = ScriptRunners.record_device_result(run.id, second.device_id, :failed, "boom")

      conn = get(ctx.conn, "#{run_path(ctx, run)}/export")

      assert response_content_type(conn, :csv) =~ "text/csv"

      body = response(conn, 200)
      [header | rows] = body |> String.trim() |> String.split("\r\n")

      assert header == "identifier,status,finished_at,output"
      assert length(rows) == 2

      assert Enum.any?(rows, &(&1 =~ first.device.identifier && &1 =~ "completed" && &1 =~ "uptime: 3 days"))
      assert Enum.any?(rows, &(&1 =~ second.device.identifier && &1 =~ "failed" && &1 =~ "boom"))
    end

    # A device answering with a formula must not have it run when the export is
    # opened in a spreadsheet.
    test "output starting with a formula character is escaped", ctx do
      run = create_run(ctx, tag: "formula-export")
      [result] = device_results(run)

      formula = ~s|=HYPERLINK("https://example.com","click")|
      1 = ScriptRunners.record_device_result(run.id, result.device_id, :completed, formula)

      body = ctx.conn |> get("#{run_path(ctx, run)}/export") |> response(200)
      [_header, row] = body |> String.trim() |> String.split("\r\n")

      assert [_identifier, "completed", _finished_at, "'" <> ^formula] =
               NimbleCSV.RFC4180.parse_string(row, skip_headers: false) |> hd()
    end

    # No finished time or output: empty cells, not "nil".
    test "a device with no result exports empty cells rather than nil", ctx do
      run = create_run(ctx, tag: "pending-export")
      [result] = device_results(run)

      body = ctx.conn |> get("#{run_path(ctx, run)}/export") |> response(200)

      refute body =~ "nil"
      assert body =~ "#{result.device.identifier},pending,,"
    end

    # The whole run, not the visible page.
    test "the export ignores the page's filters", ctx do
      run = create_run(ctx, tag: "unfiltered-export", devices: 2)
      [first, _second] = device_results(run)

      1 = ScriptRunners.record_device_result(run.id, first.device_id, :completed, ":ok")

      body = ctx.conn |> get("#{run_path(ctx, run)}/export?status=completed") |> response(200)

      rows = body |> String.trim() |> String.split("\r\n") |> tl()

      assert length(rows) == 2
    end

    # Named with the export time, since a running run's export changes.
    test "the filename carries the run's name and the time of the export", ctx do
      run = create_run(ctx, name: "Reboot the fleet", tag: "named-export")

      conn = get(ctx.conn, "#{run_path(ctx, run)}/export")

      [disposition] = get_resp_header(conn, "content-disposition")

      assert disposition =~ "reboot-the-fleet-"
      assert disposition =~ ~r/\d{4}-\d{2}-\d{2}_\d{6}\.csv/
    end

    test "another product's run cannot be exported", ctx do
      other_product = Fixtures.product_fixture(ctx.user, ctx.org, %{name: "Somewhere else"})
      other_key = Fixtures.org_key_fixture(ctx.org, ctx.user)
      other_firmware = Fixtures.firmware_fixture(other_key, other_product)
      device = Fixtures.device_fixture(ctx.org, other_product, other_firmware, %{tags: ["elsewhere"]})

      {:ok, other_run, []} =
        ScriptRunners.create(other_product, ctx.user, %{
          description: "A test run",
          name: "Not yours",
          text: "IO.puts(:hi)",
          filter_type: :identifiers,
          filter: %{identifiers: [device.identifier]}
        })

      assert_raise Ecto.NoResultsError, fn ->
        get(ctx.conn, "#{run_path(ctx, other_run)}/export")
      end
    end
  end

  # Device output can hold credentials, so reading it takes the same permission
  # as running a script on one device.
  describe "a custom role without support_script:run" do
    setup ctx do
      run = create_run(ctx, tag: "no-script-run")

      role = Fixtures.org_role_fixture(ctx.org, %{permissions: ["device:update"]})
      {:ok, org_user} = NervesHub.Accounts.get_org_user(ctx.org, ctx.user)
      {:ok, _} = NervesHub.Accounts.change_org_user_role(org_user, role)

      %{run: run}
    end

    test "is refused the run's page", ctx do
      assert_raise NervesHubWeb.UnauthorizedError, fn ->
        visit(ctx.conn, run_path(ctx, ctx.run))
      end
    end

    test "is refused the export", ctx do
      assert_raise NervesHubWeb.UnauthorizedError, fn ->
        get(ctx.conn, "#{run_path(ctx, ctx.run)}/export")
      end
    end
  end

  # A run's script is free text, so starting one also takes writing scripts.
  describe "a custom role with script_runner:create but not support_script:create" do
    setup ctx do
      {:ok, run} = ctx |> create_run(tag: "no-script-create") |> ScriptRunners.mark_finished()

      role = Fixtures.org_role_fixture(ctx.org, %{permissions: ["script_runner:create", "support_script:run"]})
      {:ok, org_user} = NervesHub.Accounts.get_org_user(ctx.org, ctx.user)
      {:ok, _} = NervesHub.Accounts.change_org_user_role(org_user, role)

      %{run: run}
    end

    test "is not offered a new run", ctx do
      ctx.conn
      |> visit(runs_path(ctx))
      |> refute_has("a[aria-label='Run a script on many devices']")
    end

    test "is refused the new run page", ctx do
      assert_raise NervesHubWeb.UnauthorizedError, fn ->
        visit(ctx.conn, new_path(ctx))
      end
    end

    test "is not offered a rerun, and is refused one", ctx do
      # The refusal crashes the LiveView, which is linked to the test.
      Process.flag(:trap_exit, true)
      {:ok, view, html} = live(ctx.conn, run_path(ctx, ctx.run))

      refute html =~ ~s(id="rerun-button")

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} = catch_exit(render_click(view, "preview-rerun", %{}))
    end
  end

  describe "pagination" do
    # Sorted by name: these runs share an `inserted_at` second, so the default
    # ordering is undefined.
    test "the runs listing paginates past 25 runs", ctx do
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["paged"]})

      for i <- 1..26 do
        create_run(ctx, name: "Run #{String.pad_leading("#{i}", 2, "0")}", tag: "paged")
      end

      session =
        ctx.conn
        |> visit("#{runs_path(ctx)}?sort=name&sort_direction=asc")
        |> assert_has("button", text: "2")
        # 26 runs, 25 a page: only the last by name is on page two.
        |> assert_has("td", text: "Run 01")
        |> refute_has("td", text: "Run 26")

      session
      |> click_button("button[phx-click='paginate'][phx-value-page='2']", "2")
      |> assert_has("td", text: "Run 26")
      |> refute_has("td", text: "Run 01")
    end

    test "no pager is offered when everything fits on one page", ctx do
      _run = create_run(ctx, tag: "unpaged")

      ctx.conn
      |> visit(runs_path(ctx))
      |> refute_has("button[phx-click='paginate']")
    end

    test "changing the page size puts the runs back on one page", ctx do
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["resized"]})

      for i <- 1..26 do
        create_run(ctx, name: "Run #{String.pad_leading("#{i}", 2, "0")}", tag: "resized")
      end

      {:ok, view, html} = live(ctx.conn, "#{runs_path(ctx)}?sort=name&sort_direction=asc")

      refute html =~ "Run 26"

      # All 26 fit at 50 a page.
      resized = render_click(view, "set-paginate-opts", %{"page-size" => "50"})

      assert resized =~ "Run 26"
    end

    # Otherwise a link could load every run of the product at once.
    test "a runs page size from the URL that isn't offered is ignored", ctx do
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["url-runs"]})

      for i <- 1..26 do
        create_run(ctx, name: "Run #{String.pad_leading("#{i}", 2, "0")}", tag: "url-runs")
      end

      {:ok, _view, html} =
        live(ctx.conn, "#{runs_path(ctx)}?sort=name&sort_direction=asc&page_size=1000&page_sizes[]=1000")

      refute html =~ "Run 26"
      refute html =~ ~s(value="1000")
    end

    test "the device results paginate past 25 devices", ctx do
      run = create_run(ctx, tag: "many-devices", devices: 26)

      results = device_results(run)
      last = List.last(results)

      session =
        ctx.conn
        |> visit(run_path(ctx, run))
        |> assert_has("button", text: "2")
        # Sorted by identifier, so the last is on page two.
        |> refute_has("td", text: last.device.identifier)

      session
      |> click_button("button[phx-click='paginate'][phx-value-page='2']", "2")
      |> assert_has("td", text: last.device.identifier)
    end

    test "the device page size can be changed", ctx do
      run = create_run(ctx, tag: "resizable-devices", devices: 26)

      last = run |> device_results() |> List.last()

      {:ok, view, html} = live(ctx.conn, run_path(ctx, run))

      refute html =~ last.device.identifier

      resized = render_click(view, "set-paginate-opts", %{"page-size" => "50"})

      assert resized =~ last.device.identifier
    end

    # Otherwise a link could load every row of a large run at once.
    test "a page size from the URL that isn't offered is ignored", ctx do
      run = create_run(ctx, tag: "url-page-size", devices: 26)

      {:ok, _view, html} = live(ctx.conn, "#{run_path(ctx, run)}?page_size=1000&page_sizes[]=1000")

      rows = Regex.scan(~r/id="device-result-\d+"/, html)
      assert length(rows) == 25
      refute html =~ ~s(value="1000")
    end

    test "an offered page size from the URL is used", ctx do
      run = create_run(ctx, tag: "url-page-size-ok", devices: 26)

      {:ok, _view, html} = live(ctx.conn, "#{run_path(ctx, run)}?page_size=50")

      assert length(Regex.scan(~r/id="device-result-\d+"/, html)) == 26
    end

    # Filtering returns to page one, or a filter from page three could show nothing.
    test "filtering the device results returns to the first page", ctx do
      run = create_run(ctx, tag: "filtered-paging", devices: 26)

      [first | _rest] = device_results(run)

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      # To page two, then filter to a device that sorts first.
      _page_two = render_click(view, "paginate", %{"page" => "2"})

      filtered = render_change(view, "update-filters", %{"identifier" => first.device.identifier})

      assert filtered =~ first.device.identifier
    end
  end

  # Each event is refused on the server even when sent by hand.
  describe "a viewer" do
    setup ctx do
      run = ctx |> create_run(name: "Read only", description: "As it was") |> complete()

      {1, _} =
        OrgUser
        |> where([ou], ou.org_id == ^ctx.org.id and ou.user_id == ^ctx.user.id)
        |> Repo.update_all(set: [role: :view])

      Process.flag(:trap_exit, true)

      %{run: run}
    end

    test "cannot open the new run form", ctx do
      assert_raise NervesHubWeb.UnauthorizedError, fn ->
        visit(ctx.conn, "#{runs_path(ctx)}/new")
      end
    end

    test "cannot rerun a run", ctx do
      {:ok, view, _html} = live(ctx.conn, run_path(ctx, ctx.run))

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} = catch_exit(render_click(view, "rerun", %{}))

      assert [_only_the_original] = all_by_product(ctx.product)
    end

    test "cannot change a run's description", ctx do
      {:ok, view, _html} = live(ctx.conn, run_path(ctx, ctx.run))

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(render_submit(view, "save-description", %{"script_runner" => %{"description" => "Changed"}}))

      assert Repo.reload!(ctx.run).description == "As it was"
    end

    test "cannot delete a run", ctx do
      {:ok, view, _html} = live(ctx.conn, run_path(ctx, ctx.run))

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} = catch_exit(render_click(view, "delete-run", %{}))

      assert Repo.get(ScriptRunner, ctx.run.id)
    end
  end

  describe "a run's outcome in the list" do
    test "a run still going shows how many devices have finished", ctx do
      run = create_run(ctx, tag: "going", devices: 3)
      {:ok, run} = ScriptRunners.mark_running(run)
      [first | _rest] = device_results(run)
      1 = ScriptRunners.record_device_result(run.id, first.device_id, :completed, ":ok")

      ctx.conn
      |> visit(runs_path(ctx))
      |> assert_has("#script-run-#{run.id} [data-outcome]", text: "Running")
      |> assert_has("#script-run-#{run.id} [data-outcome]", text: "1 / 3")
      |> assert_has("#script-run-#{run.id} [data-status='completed']")
      |> refute_has("#script-run-#{run.id} [data-outcome]", text: "problem")
    end

    test "a run still going names its problems so far", ctx do
      run = create_run(ctx, tag: "going-badly", devices: 2)
      {:ok, run} = ScriptRunners.mark_running(run)
      [first | _rest] = device_results(run)
      1 = ScriptRunners.record_device_result(run.id, first.device_id, :timed_out, nil)

      ctx.conn
      |> visit(runs_path(ctx))
      |> assert_has("#script-run-#{run.id} [data-outcome]", text: "Running · 1 problem")
      |> assert_has("#script-run-#{run.id} [data-status='timed_out']")
    end

    test "a finished run with every device completed says so", ctx do
      run = ctx |> create_run(tag: "clean", devices: 2) |> complete()

      ctx.conn
      |> visit(runs_path(ctx))
      |> assert_has("#script-run-#{run.id} [data-outcome]", text: "All completed")
      |> assert_has("#script-run-#{run.id} [data-outcome]", text: "2 / 2")
    end

    test "a finished run with problems counts them against the devices that were ok", ctx do
      run = create_run(ctx, tag: "rough", devices: 3)
      [first, second, third] = device_results(run)
      1 = ScriptRunners.record_device_result(run.id, first.device_id, :completed, ":ok")
      1 = ScriptRunners.record_device_result(run.id, second.device_id, :offline, nil)
      1 = ScriptRunners.record_device_result(run.id, third.device_id, :abandoned, nil)
      {:ok, run} = ScriptRunners.mark_finished(run)

      ctx.conn
      |> visit(runs_path(ctx))
      |> assert_has("#script-run-#{run.id} [data-outcome]", text: "2 problems")
      |> assert_has("#script-run-#{run.id} [data-outcome]", text: "1 / 3 ok")
      |> assert_has("#script-run-#{run.id} [data-status='offline']")
      |> assert_has("#script-run-#{run.id} [data-status='abandoned']")
    end
  end

  describe "the outcome chips" do
    setup ctx do
      pending = create_run(ctx, name: "Waiting", tag: "chip-pending")
      clean = ctx |> create_run(name: "Clean", tag: "chip-clean") |> complete()

      rough = create_run(ctx, name: "Rough", tag: "chip-rough")
      [result] = device_results(rough)
      1 = ScriptRunners.record_device_result(rough.id, result.device_id, :timed_out, nil)
      {:ok, rough} = ScriptRunners.mark_finished(rough)

      %{pending: pending, clean: clean, rough: rough}
    end

    test "each chip counts the runs it would show", ctx do
      ctx.conn
      |> visit(runs_path(ctx))
      |> assert_has("#outcome-all[data-selected='true']", text: "All 3")
      |> assert_has("#outcome-running", text: "Running 1")
      |> assert_has("#outcome-problems", text: "With problems 1")
      |> assert_has("#outcome-completed", text: "Completed 1")
    end

    test "a chip narrows the list to its runs", ctx do
      session = visit(ctx.conn, runs_path(ctx))

      session
      |> choose("With problems", exact: false)
      |> assert_has("#outcome-problems[data-selected='true']")
      |> assert_has("td", text: "Rough")
      |> refute_has("td", text: "Clean")
      |> refute_has("td", text: "Waiting")

      session
      |> choose("Completed", exact: false)
      |> assert_has("td", text: "Clean")
      |> refute_has("td", text: "Rough")

      session
      |> choose("Running", exact: false)
      |> assert_has("td", text: "Waiting")
      |> refute_has("td", text: "Clean")
    end

    # Chip counts follow the search.
    test "the chip counts follow the search", ctx do
      {:ok, view, _html} = live(ctx.conn, runs_path(ctx))

      html = render_change(view, "update-filters", %{"search" => "Rough", "outcome" => ""})

      assert text_of(html, "#outcome-all") == "All 1"
      assert text_of(html, "#outcome-problems") == "With problems 1"
      assert text_of(html, "#outcome-completed") == "Completed 0"
    end

    test "clearing the filters brings every run back", ctx do
      ctx.conn
      |> visit("#{runs_path(ctx)}?search=nothing-matches-this")
      |> assert_has("#no-matching-runs", text: "No runs match these filters.")
      |> refute_has("#no-runs")
      |> click_link("Clear filters")
      |> assert_has("td", text: "Clean")
      |> assert_has("td", text: "Rough")
    end
  end

  describe "the list with no runs" do
    test "offers to run a script", ctx do
      ctx.conn
      |> visit(runs_path(ctx))
      |> assert_has("#no-runs a", text: "Run a script")
      |> refute_has("#no-matching-runs")
    end

    test "a viewer is not offered to run one", ctx do
      {1, _} =
        OrgUser
        |> where([ou], ou.org_id == ^ctx.org.id and ou.user_id == ^ctx.user.id)
        |> Repo.update_all(set: [role: :view])

      ctx.conn
      |> visit(runs_path(ctx))
      |> assert_has("#no-runs", text: "doesn’t have any Script Runs yet")
      |> refute_has("#no-runs a")
      |> refute_has("a", text: "Run a script")
    end
  end

  describe "the new run's targeting" do
    test "says what is still needed until the devices are chosen", ctx do
      {:ok, view, html} = live(ctx.conn, new_path(ctx))

      assert text_of(html, "#target-count") == "0 devices"
      assert html =~ "Choose devices in section 2."
      assert html =~ ~s(id="run-script")
      assert text_of(html, "#run-script") == "Run script"

      tags = render_change(view, "validate", %{"script_runner" => %{"filter_type" => "tags"}})

      assert tags =~ "Add tags and choose which devices match."
    end

    test "counts the devices the filter matches, and how many are online", ctx do
      [online, _offline] =
        for _ <- 1..2, do: Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["counted"]})

      _untagged = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["other"]})

      {:ok, connection} = Devices.Connections.device_connecting(online.org_id, online.product_id, online.id)
      Devices.Connections.device_connected(connection.id)

      {:ok, view, _html} = live(ctx.conn, new_path(ctx))

      html =
        render_change(view, "validate", %{
          "script_runner" => %{"filter_type" => "tags", "filter" => %{"tags" => "counted", "tag_operator" => "or"}}
        })

      assert text_of(html, "#target-count") == "2 devices"
      assert text_of(html, "#target-connections") =~ "1 online"
      assert text_of(html, "#target-connections") =~ "1 offline now"
      assert text_of(html, "#run-script") == "Run on 2 devices"
      refute html =~ ~s(id="run-script" disabled)
    end

    test "a filter matching nothing says so and cannot be run", ctx do
      {:ok, view, _html} = live(ctx.conn, new_path(ctx))

      html =
        render_change(view, "validate", %{
          "script_runner" => %{"filter_type" => "tags", "filter" => %{"tags" => "nobody", "tag_operator" => "and"}}
        })

      assert html =~ "No devices match yet."
      assert text_of(html, "#run-script") == "Run script"
    end

    test "the rail says what the run was copied from and how it targets", ctx do
      Fixtures.support_script_fixture(ctx.product, ctx.user, %{name: "Reboot device", text: "reboot"})

      ctx.conn
      |> visit(new_path(ctx))
      |> assert_has("#targeting dd", text: "Not chosen")
      |> assert_has("#targeting dd", text: "Nothing")
      |> copy_script("Reboot device")
      |> choose_filter_type("tags", "Tags")
      |> choose("Devices with every tag", exact: false)
      |> assert_has("#targeting dd", text: "Reboot device")
      |> assert_has("#targeting dd", text: "Tags, every tag")
    end

    test "choosing Shell is reflected in the code's hints", ctx do
      ctx.conn
      |> visit(new_path(ctx))
      |> assert_has("#targeting dd", text: "Elixir")
      |> choose("#script-section input[value='shell']", "Shell")
      |> assert_has("#targeting dd", text: "Shell")
      |> assert_has("textarea[placeholder='# Shell code to run on each device']")
      |> assert_has("span", text: "Make sure this is valid shell")
    end
  end

  describe "the tag operator cards" do
    test "each card shows what it matches with the tags typed", ctx do
      {:ok, view, html} = live(ctx.conn, new_path(ctx))

      refute html =~ ~s(id="tag-operator")

      # Before any tag, each card shows its general description.
      untagged = render_change(view, "validate", %{"script_runner" => %{"filter_type" => "tags"}})

      assert text_of(untagged, "#tag-operator-and") =~
               "A device needs every tag listed. Other tags on the device don't matter."

      assert text_of(untagged, "#tag-operator-or") =~ "A device needs at least one of the tags listed."

      three =
        render_change(view, "validate", %{
          "script_runner" => %{"filter_type" => "tags", "filter" => %{"tags" => "cellular, production, eu"}}
        })

      assert text_of(three, "#tag-operator-and") =~ "A device needs every one of cellular, production and eu."
      assert text_of(three, "#tag-operator-or") =~ "A device needs cellular, production or eu. One is enough."

      html =
        render_change(view, "validate", %{
          "script_runner" => %{"filter_type" => "tags", "filter" => %{"tags" => "cellular, production"}}
        })

      assert text_of(html, "#tag-operator-and") =~
               "A device needs both cellular and production. Other tags on the device don't matter."

      assert text_of(html, "#tag-operator-and") =~ "✓ cellular, production ✓ cellular, production, other-tag ✕ cellular"

      assert text_of(html, "#tag-operator-or") =~ "A device needs cellular or production. One is enough."
      assert text_of(html, "#tag-operator-or") =~ "✓ cellular, production ✓ cellular ✕ other-tag"

      # Nothing chosen by default.
      refute html =~ ~s(id="tag-operator-and" data-selected="true")
      refute html =~ ~s(id="tag-operator-or" data-selected="true")
    end

    test "the chosen card is marked", ctx do
      ctx.conn
      |> visit(new_path(ctx))
      |> choose_filter_type("tags", "Tags")
      |> choose("Devices with every tag", exact: false)
      |> assert_has("#tag-operator-and[data-selected='true']")
      |> assert_has("#tag-operator-or[data-selected='false']")
    end

    test "every tag means a device needs them all, and any tag means one is enough", ctx do
      both = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["cellular", "production", "eu"]})
      _one = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["cellular"]})

      {:ok, view, _html} = live(ctx.conn, new_path(ctx))

      every =
        render_change(view, "validate", %{
          "script_runner" => %{
            "filter_type" => "tags",
            "filter" => %{"tags" => "cellular, production", "tag_operator" => "and"}
          }
        })

      assert text_of(every, "#target-count") == "1 device"

      any =
        render_change(view, "validate", %{
          "script_runner" => %{
            "filter_type" => "tags",
            "filter" => %{"tags" => "cellular, production", "tag_operator" => "or"}
          }
        })

      assert text_of(any, "#target-count") == "2 devices"
      assert both.tags == ["cellular", "production", "eu"]
    end
  end

  describe "typed identifiers" do
    test "unmatched identifiers are shown as they are typed, and can be removed", ctx do
      device = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware)

      {:ok, view, _html} = live(ctx.conn, new_path(ctx))

      html =
        render_change(view, "validate", %{
          "script_runner" => %{
            "filter_type" => "identifiers",
            "filter" => %{"identifiers" => "#{device.identifier}\nghost-one, ghost-two"}
          }
        })

      assert text_of(html, "#unmatched-identifiers") =~ "2 match no device ghost-one, ghost-two"
      assert text_of(html, "#target-count") == "1 device"
      assert html =~ "One per line, or separated by commas. 3 identifiers."
      assert text_of(html, "#targeting") =~ "3 identifiers, 2 unmatched"

      removed = render_click(view, "remove-unmatched", %{})

      refute removed =~ ~s(id="unmatched-identifiers")
      assert removed =~ "One per line, or separated by commas. 1 identifier."
      assert text_of(removed, "#script_runner_filter_0_identifiers") == device.identifier
    end

    test "one unmatched identifier is spoken of in the singular", ctx do
      {:ok, view, _html} = live(ctx.conn, new_path(ctx))

      html =
        render_change(view, "validate", %{
          "script_runner" => %{"filter_type" => "identifiers", "filter" => %{"identifiers" => "ghost"}}
        })

      assert text_of(html, "#unmatched-identifiers") =~ "1 matches no device ghost"
    end
  end

  describe "an uploaded CSV" do
    @describetag :tmp_dir

    test "can be removed to choose another", %{tmp_dir: tmp_dir} = ctx do
      device = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware)
      path = Path.join(tmp_dir, "fleet.csv")
      :ok = File.write(path, "identifier\n#{device.identifier}\nghost\n")

      ctx.conn
      |> visit(new_path(ctx))
      |> choose_filter_type("identifiers", "Device identifiers")
      |> click_button("#identifier-source-csv", "Upload a CSV")
      |> upload("Choose a CSV file", path)
      |> assert_has("#csv-summary", text: "fleet.csv - 2 identifiers")
      |> assert_has("#target-count", text: "1 device")
      # Not offered for a CSV; its contents aren't editable here.
      |> assert_has("#unmatched-identifiers", text: "ghost")
      |> refute_has("#unmatched-identifiers button")
      |> click_button("Remove")
      |> refute_has("#csv-summary")
      |> assert_has("label", text: "Choose a CSV file")
      |> assert_has("#target-count", text: "0 devices")
    end
  end

  describe "the deployment group checklist" do
    setup ctx do
      alpha = Fixtures.deployment_group_fixture(ctx.firmware, %{name: "Alpha fleet", user: ctx.user})
      beta = Fixtures.deployment_group_fixture(ctx.firmware, %{name: "Beta fleet", user: ctx.user})

      for _ <- 1..2, do: Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{deployment_id: alpha.id})
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{deployment_id: beta.id})

      %{alpha: alpha, beta: beta}
    end

    test "lists each group, and counts the devices of those ticked", ctx do
      {:ok, view, html} = live(ctx.conn, new_path(ctx))

      refute html =~ ~s(id="deployment-groups")

      html = render_change(view, "validate", %{"script_runner" => %{"filter_type" => "deployment_groups"}})

      assert text_of(html, "#deployment-groups") =~ "Alpha fleet"
      assert text_of(html, "#deployment-groups") =~ "Beta fleet"

      both =
        render_change(view, "validate", %{
          "script_runner" => %{
            "filter_type" => "deployment_groups",
            "filter" => %{"deployment_group_ids" => ["", to_string(ctx.alpha.id), to_string(ctx.beta.id)]}
          }
        })

      assert text_of(both, "#target-count") == "3 devices"
      assert text_of(both, "#targeting") =~ "2 deployment groups"
      assert text_of(both, "#groups-chosen") == "2 groups chosen · 3 devices"

      # Unticking the last box sends only the empty value, clearing the list.
      none =
        render_change(view, "validate", %{
          "script_runner" => %{"filter_type" => "deployment_groups", "filter" => %{"deployment_group_ids" => [""]}}
        })

      assert text_of(none, "#target-count") == "0 devices"
      assert none =~ "Choose at least one deployment group."
    end

    # Filtering only hides rows, so a hidden ticked group stays in the run.
    test "the filter narrows the list without dropping a ticked group", ctx do
      {:ok, view, _html} = live(ctx.conn, new_path(ctx))

      ticked = %{
        "filter_type" => "deployment_groups",
        "filter" => %{"deployment_group_ids" => ["", to_string(ctx.alpha.id)]}
      }

      html = render_change(view, "validate", %{"script_runner" => ticked, "group_query" => "beta"})

      assert html =~ ~s(placeholder="Filter 2 groups...")
      assert html =~ ~r/id="deployment-group-#{ctx.alpha.id}" [^>]*class="hidden/
      refute html =~ ~r/id="deployment-group-#{ctx.beta.id}" [^>]*class="hidden/
      assert text_of(html, "#target-count") == "2 devices"
      assert text_of(html, "#groups-chosen") == "1 group chosen · 2 devices"

      nothing = render_change(view, "validate", %{"script_runner" => ticked, "group_query" => "gamma"})

      assert text_of(nothing, "#no-matching-groups") == "No group matches “gamma”."
    end

    test "starts a run against the ticked groups", ctx do
      ctx.conn
      |> visit(new_path(ctx))
      |> fill_in_script("Alpha only", "IO.puts(:hi)")
      |> choose_filter_type("deployment_groups", "Deployment groups")
      |> check("Alpha fleet", exact: false)
      |> assert_has("#run-script", text: "Run on 2 devices")
      |> submit()
      |> assert_path(runs_path(ctx))
      |> assert_has("td", text: "Alpha only")

      assert %ScriptRunner{filter: %{deployment_group_ids: ids}, device_count: 2} =
               Repo.get_by!(ScriptRunner, name: "Alpha only")

      assert ids == [ctx.alpha.id]
    end
  end

  describe "the required description" do
    test "a run without one is refused with an error on the field", ctx do
      Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware, %{tags: ["undescribed"]})

      {:ok, view, _html} = live(ctx.conn, new_path(ctx))

      submitted =
        render_submit(view, "create-run", %{
          "script_runner" => %{
            "name" => "No reason",
            "text" => "IO.puts(:hi)",
            "description" => "",
            "filter_type" => "tags",
            "filter" => %{"tags" => "undescribed", "tag_operator" => "or"}
          }
        })

      assert submitted =~ "can&#39;t be blank"
      refute Repo.get_by(ScriptRunner, name: "No reason")
    end

    test "cannot be emptied once the run has started", ctx do
      run = create_run(ctx, tag: "kept-description", description: "Checking the modem")

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      render_click(view, "edit-description", %{})
      html = render_submit(view, "save-description", %{"script_runner" => %{"description" => ""}})

      # The editor stays open with the error; nothing is saved.
      assert html =~ ~s(id="description-form")
      assert html =~ "can&#39;t be blank"
      assert Repo.reload!(run).description == "Checking the modem"
    end
  end

  describe "the run's details" do
    test "names who created the run", ctx do
      run = create_run(ctx, tag: "created")

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("#created-by dd", text: ctx.user.name)
    end

    test "a creator who has since been removed is not named", ctx do
      run = create_run(ctx, tag: "orphaned")
      other = Fixtures.user_fixture()
      {1, _} = Repo.update_all(where(ScriptRunner, [sr], sr.id == ^run.id), set: [created_by_id: other.id])

      {1, _} =
        Repo.update_all(where(User, [u], u.id == ^other.id),
          set: [deleted_at: DateTime.truncate(DateTime.utc_now(), :second)]
        )

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("#created-by dd", text: "A removed user")
    end

    test "a pending run is waiting to start, with no duration", ctx do
      run = create_run(ctx, tag: "unstarted")

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("#run-status", text: "Pending")
      |> assert_has("#run-progress", text: "Waiting to start")
      |> refute_has("#run-duration")
      |> assert_has("#run-facts dd", text: "Not yet")
      |> refute_has("#run-facts dd", text: "Still running")
    end

    test "a running run says how long it has been going", ctx do
      run = create_run(ctx, tag: "started")
      {:ok, run} = ScriptRunners.mark_running(run)

      {1, _} =
        Repo.update_all(where(ScriptRunner, [sr], sr.id == ^run.id),
          set: [started_at: DateTime.add(DateTime.utc_now(), -14, :minute)]
        )

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("#run-status", text: "Running")
      |> assert_has("#run-duration", text: "Running for")
      |> assert_has("#run-duration", text: "14 min")
      |> refute_has("#run-progress", text: "Waiting to start")
    end

    test "a finished run says how long it took", ctx do
      run = create_run(ctx, tag: "timed")
      {:ok, run} = ScriptRunners.mark_running(run)
      run = complete(run)
      started = DateTime.add(run.finished_at, -45, :second)
      {1, _} = Repo.update_all(where(ScriptRunner, [sr], sr.id == ^run.id), set: [started_at: started])

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("#run-duration", text: "Took")
      |> assert_has("#run-duration", text: "45 s")
    end

    test "only the statuses the run has get a figure", ctx do
      run = create_run(ctx, tag: "figures", devices: 2)
      [first, second] = device_results(run)
      1 = ScriptRunners.record_device_result(run.id, first.device_id, :completed, ":ok")
      1 = ScriptRunners.record_device_result(run.id, second.device_id, :unsupported, nil)

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("#figure-completed", text: "1")
      |> assert_has("#figure-unsupported", text: "1")
      |> refute_has("#figure-timed_out")
      |> refute_has("#figure-offline")
    end

    test "the script can be copied", ctx do
      run = create_run(ctx, tag: "copyable", text: "Nerves.Runtime.reboot()")

      ctx.conn
      |> visit(run_path(ctx, run))
      |> assert_has("#copy-script[phx-hook='CopyToClipboard'][data-copy-value='Nerves.Runtime.reboot()']")
    end
  end

  describe "the rerun dialog" do
    test "names the new run and says nothing changed when the fleet has not", ctx do
      run = ctx |> create_run(name: "Reboot", tag: "same") |> complete()

      ctx.conn
      |> visit(run_path(ctx, run))
      |> click_button("Rerun")
      |> assert_has("#rerun-modal dd", text: "Reboot copy 1")
      |> assert_has("#rerun-target", text: "(unchanged)")
      |> assert_has("#start-rerun", text: "Start rerun on 1 device")
      |> refute_has("#rerun-nothing")
    end

    test "cancelling closes it without starting anything", ctx do
      run = ctx |> create_run(tag: "cancelled-rerun") |> complete()

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      assert render_click(view, "preview-rerun", %{}) =~ ~s(id="rerun-modal")
      refute render_click(view, "cancel-rerun", %{}) =~ ~s(id="rerun-modal")
      assert [_only_the_original] = all_by_product(ctx.product)
    end

    test "cannot be started when nothing matches", ctx do
      device = Fixtures.device_fixture(ctx.org, ctx.product, ctx.firmware)

      {:ok, run, []} =
        ScriptRunners.create(ctx.product, ctx.user, %{
          description: "A test run",
          name: "Vanished",
          text: "IO.puts(:hi)",
          filter_type: :identifiers,
          filter: %{identifiers: [device.identifier]}
        })

      run = complete(run)
      {:ok, _deleted} = Devices.delete_device(device)

      ctx.conn
      |> visit(run_path(ctx, run))
      |> click_button("Rerun")
      |> assert_has("#start-rerun[disabled]", text: "Start the new run")
    end
  end

  describe "the delete dialog" do
    test "says what will go before anything does", ctx do
      run = create_run(ctx, name: "Doomed", tag: "doomed", devices: 2)
      [first, _second] = device_results(run)
      1 = ScriptRunners.record_device_result(run.id, first.device_id, :completed, ":ok")

      ctx.conn
      |> visit(run_path(ctx, run))
      |> click_button("#delete-button", "Delete")
      |> assert_has("#delete-modal-title", text: "Delete “Doomed”?")
      |> assert_has("#delete-modal-description", text: "the recorded output of all 2 devices")
      |> assert_has("#delete-modal dd", text: ctx.user.name)
      |> assert_has("#delete-modal dd", text: "1 completed · 1 pending")
      |> assert_has("#delete-modal a[href='#{run_path(ctx, run)}/export']", text: "Export CSV first")

      assert Repo.get(ScriptRunner, run.id)
    end

    test "cancelling keeps the run", ctx do
      run = create_run(ctx, tag: "spared")

      {:ok, view, _html} = live(ctx.conn, run_path(ctx, run))

      assert render_click(view, "confirm-delete", %{}) =~ ~s(id="delete-modal")
      refute render_click(view, "cancel-delete", %{}) =~ ~s(id="delete-modal")
      assert Repo.get(ScriptRunner, run.id)
    end

    test "confirming deletes the run", ctx do
      run = create_run(ctx, name: "Gone soon", tag: "confirmed")

      ctx.conn
      |> visit(run_path(ctx, run))
      |> click_button("#delete-button", "Delete")
      |> click_button("#confirm-delete", "Delete run")
      |> assert_path(runs_path(ctx))
      |> refute_has("td", text: "Gone soon")

      refute Repo.get(ScriptRunner, run.id)
    end
  end

  defp position(html, text) do
    case :binary.match(html, text) do
      {at, _length} -> at
      :nomatch -> flunk("expected to find #{inspect(text)} in the rendered page")
    end
  end

  # Fills section 1: name, code and description.
  defp fill_in_script(session, name, code) do
    session
    |> fill_in("Name", with: name)
    |> fill_in("Code", with: code)
    |> fill_in("Description", with: "A test run", exact: false)
  end

  # Filter type labels are also field labels, so the radio is picked by value.
  defp choose_filter_type(session, value, label) do
    choose(session, "#filter-type input[value='#{value}']", label)
  end

  # The picker shares its label with the options, so match it in part.
  defp copy_script(session, name) do
    select(session, "#copy-from-script", "Start from a support script", option: name, exact: false)
  end

  # "Finished" over the total, e.g. "2 / 3".
  defp finished(html), do: text_of(html, "#finished-figure")

  # The matched element's text, whitespace collapsed.
  defp text_of(html, selector) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp table(html), do: region(html, "device-results")

  defp region(html, id) do
    [_before, within] = String.split(html, ~s(id="#{id}"), parts: 2)
    within
  end
end
