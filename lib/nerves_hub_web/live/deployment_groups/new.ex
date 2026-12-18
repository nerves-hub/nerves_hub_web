defmodule NervesHubWeb.Live.DeploymentGroups.New do
  use NervesHubWeb, :live_view

  alias NervesHub.Devices
  alias NervesHub.Firmwares
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.WorkflowDraft
  alias NervesHub.ManagedDeployments.WorkflowPreview
  alias NervesHub.ManagedDeployments.WorkflowTemplates
  alias NervesHub.Types.Tag
  alias NervesHubWeb.Components.Fleet
  alias NervesHubWeb.Components.WorkflowBuilder
  alias NervesHubWeb.Mounts.RequireEveryDevice

  on_mount(RequireEveryDevice)

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def mount(params, _session, %{assigns: %{current_scope: scope}} = socket) do
    if Firmwares.count(scope.product) == 0 do
      socket
      |> assign(:firmware_required, true)
      |> sidebar_tab(:deployments)
      |> ok()
    else
      platforms = Firmwares.get_unique_platforms(scope.product)

      socket
      |> page_title("New Deployment - #{scope.product.name}")
      |> sidebar_tab(:deployments)
      |> assign(:firmware_required, false)
      |> assign(:platforms, platforms)
      |> assign(:architectures, [])
      |> assign(:platform, nil)
      |> assign(:architecture, nil)
      |> assign(:firmwares, [])
      |> assign(:available_tags, Devices.distinct_tags_for_product(scope.product))
      |> assign(:form, to_form(ManagedDeployments.new_deployment_group()))
      |> assign(:rollout, "all_at_once")
      |> assign(:matching, nil)
      |> assign(:update_seconds, nil)
      |> assign(:rollout_options, rollout_options(nil, nil))
      |> preselect_firmware(Firmwares.get_by_uuid(scope.product, params["firmware"]))
      |> count_matching(%{})
      |> ok()
    end
  end

  # A `firmware` param (a UUID) starts the form with that firmware's platform,
  # architecture and firmware chosen.
  defp preselect_firmware(socket, nil), do: socket

  defp preselect_firmware(socket, %Firmware{} = firmware) do
    product = socket.assigns.current_scope.product

    form =
      ManagedDeployments.new_deployment_group()
      |> Ecto.Changeset.change(platform: firmware.platform, architecture: firmware.architecture, firmware: firmware.id)
      |> to_form()

    # The dropdown lists the newest 25, which an older build isn't among.
    firmwares = Firmwares.get_firmwares(product, firmware.platform, firmware.architecture)
    firmwares = if Enum.any?(firmwares, &(&1.id == firmware.id)), do: firmwares, else: firmwares ++ [firmware]

    socket
    |> assign(:platform, firmware.platform)
    |> assign(:architecture, firmware.architecture)
    |> assign(:architectures, Firmwares.get_unique_architectures(product))
    |> assign(:firmwares, firmwares)
    |> assign(:form, form)
  end

  @impl Phoenix.LiveView
  @decorate requires_permission(:"deployment_group:create")
  def handle_event(
        "update-form",
        %{"_target" => ["deployment_group", "platform"], "deployment_group" => %{"platform" => platform} = params},
        socket
      ) do
    architectures = Firmwares.get_unique_architectures(socket.assigns.current_scope.product)

    socket
    |> assign(:platform, platform)
    |> assign(:architectures, architectures)
    |> assign(:architecture, nil)
    |> assign(:firmwares, [])
    |> count_matching(params["conditions"])
    |> noreply()
  end

  @decorate requires_permission(:"deployment_group:create")
  def handle_event(
        "update-form",
        %{
          "_target" => ["deployment_group", "architecture"],
          "deployment_group" => %{"architecture" => architecture} = params
        },
        socket
      ) do
    firmwares =
      Firmwares.get_firmwares(socket.assigns.current_scope.product, socket.assigns.platform, architecture)

    socket
    |> assign(:firmwares, firmwares)
    |> assign(:architecture, architecture)
    |> count_matching(params["conditions"])
    |> noreply()
  end

  # The matching conditions change which devices the group would start with,
  # and so what each way of rolling out covers.
  @decorate requires_membership()
  def handle_event("update-form", %{"_target" => ["deployment_group", "conditions", _field]} = data, socket) do
    socket
    |> assign(:rollout, data["rollout"] || socket.assigns.rollout)
    |> count_matching(get_in(data, ["deployment_group", "conditions"]))
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("update-form", data, socket) do
    socket
    |> assign(:rollout, data["rollout"] || socket.assigns.rollout)
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("recover-form", %{"deployment_group" => params} = data, socket) do
    socket
    |> assign(:form, to_form(params, as: :deployment_group))
    |> assign(:rollout, data["rollout"] || socket.assigns.rollout)
    |> then(fn socket ->
      if platform = socket.assigns.form["platform"].value do
        architectures = Firmwares.get_unique_architectures(socket.assigns.current_scope.product)

        socket
        |> assign(:platform, platform)
        |> assign(:architectures, architectures)
      else
        socket
      end
    end)
    |> then(fn socket ->
      if architecture = socket.assigns.form["architecture"].value do
        %{current_scope: scope} = socket.assigns

        firmwares =
          Firmwares.get_firmwares(scope.product, socket.assigns.platform, architecture)

        socket
        |> assign(:firmwares, firmwares)
        |> assign(:architecture, architecture)
      else
        socket
      end
    end)
    |> count_matching(params["conditions"])
    |> noreply()
  end

  # def handle_event("platform-selected", %{"deployment_group" => %{"platform" => platform}}, socket) do
  #   authorized!(:"deployment_group:create", socket.assigns.current_scope)

  #   %{product: product} = socket.assigns

  #   raise("here: #{platform}")

  #   architectures = Firmwares.get_unique_architectures(product)

  #   dbg(architectures)

  #   socket
  #   |> assign(:platform, platform)
  #   |> assign(:architectures, architectures)
  #   |> assign(:architecture, nil)
  #   |> assign(:firmwares, [])
  #   |> noreply()
  # end

  # def handle_event("architecture-selected", %{"deployment_group" => %{"architecture" => architecture}}, socket) do
  #   authorized!(:"deployment_group:create", socket.assigns.current_scope)

  #   dbg("here: #{architecture}")

  #   %{product: product} = socket.assigns

  #   firmwares =
  #     Firmwares.get_firmwares(product, socket.assigns.platform, architecture)

  #   socket
  #   |> assign(:firmwares, firmwares)
  #   |> assign(:architecture, architecture)
  #   |> noreply()
  # end

  # A group starts with a release of the firmware picked here, so making one
  # takes the permission a release does as well.
  @decorate requires_permission(:"deployment_group:create")
  @decorate requires_permission(:"deployment_group:release:manage")
  def handle_event("create-deployment-group", %{"deployment_group" => params}, socket) do
    %{user: user, org: org, product: product} = socket.assigns.current_scope

    firmware = Firmwares.get_by_id(product, params["firmware"])
    workflow = rollout_workflow(socket.assigns.rollout, socket.assigns.matching)

    ManagedDeployments.create_deployment_group(params, product, firmware, user, workflow_definition: workflow)
    |> case do
      {:ok, deployment_group} ->
        socket
        |> put_flash(:info, "Deployment Group created")
        |> push_navigate(to: ~p"/org/#{org}/#{product}/deployment_groups/#{deployment_group}")
        |> noreply()

      {:error, changeset} ->
        socket
        |> put_flash(:error, "There was an error creating the deployment")
        |> assign(:form, to_form(changeset))
        |> noreply()
    end
  end

  @impl Phoenix.LiveView
  def handle_async(:matching, {:ok, {fleet, update_seconds}}, socket) do
    socket
    |> assign(:matching, fleet)
    |> assign(:update_seconds, update_seconds)
    |> assign(:rollout_options, rollout_options(fleet, update_seconds))
    |> keep_offered_rollout()
    |> noreply()
  end

  # The form works without the count, so a failure only leaves it out.
  def handle_async(:matching, {:exit, _reason}, socket) do
    socket
    |> assign(:matching, :unavailable)
    |> assign(:rollout_options, rollout_options(nil, nil))
    |> keep_offered_rollout()
    |> noreply()
  end

  # Site by site goes once fewer than two tags are left to take, or the count
  # fails. The form goes back to All at once rather than keep a choice it no
  # longer shows, which would make the group without a workflow.
  defp keep_offered_rollout(socket) do
    %{rollout: rollout, rollout_options: options} = socket.assigns

    if Enum.any?(options, &(&1.key == rollout)),
      do: socket,
      else: assign(socket, :rollout, "all_at_once")
  end

  # The devices the group would start with, read again as its matching
  # conditions change, so each way of rolling out is sized for them. A count
  # still running is replaced by the newer one.
  defp count_matching(socket, conditions) do
    %{current_scope: %{product: product}, platform: platform, architecture: architecture} = socket.assigns
    conditions = conditions || %{}
    update_seconds = socket.assigns.update_seconds

    tags =
      case Tag.cast(conditions["tags"] || "") do
        {:ok, tags} -> tags
        _invalid -> []
      end

    opts = [
      match: if(conditions["tag_operator"] == "or", do: :any, else: :all),
      platform: platform,
      architecture: architecture,
      version: conditions["version"]
    ]

    start_async(socket, :matching, fn ->
      {WorkflowPreview.unassigned_fleet(product, tags, opts), update_seconds || WorkflowPreview.typical_update(product)}
    end)
  end

  # The workflow a group is made with: none for All at once, or the picked
  # template's steps. Site by site takes its tags from the devices counted,
  # so it's none until they have been.
  defp rollout_workflow("all_at_once", _fleet), do: nil

  defp rollout_workflow(key, fleet) do
    fleet = if is_map(fleet), do: fleet, else: %{total: 0, buckets: []}

    case WorkflowTemplates.get(key, fleet) do
      nil -> nil
      template -> WorkflowDraft.to_definition(template.steps)
    end
  end

  # The ways a release can roll out, as the form offers them: every device
  # at once, then each template the devices counted can use, each with how
  # long a release would take with them.
  defp rollout_options(fleet, update_seconds) do
    counted = if is_map(fleet), do: fleet, else: %{total: 0, buckets: []}
    # With no devices to cover, every time would be a watch's on its own.
    seconds = if is_map(fleet) and counted.total > 0 and update_seconds, do: elem(update_seconds, 0)

    templates =
      for template <- WorkflowTemplates.list(counted) do
        counts = seconds && WorkflowPreview.counts(template.steps, counted)
        minutes = seconds && WorkflowPreview.step_minutes(template.steps, counts, seconds)

        %{
          key: Atom.to_string(template.key),
          name: template.name,
          brief: template.brief,
          detail: template_detail(template.steps, minutes),
          steps: preview_steps(template.steps, counts)
        }
      end

    [all_at_once(counted.total, seconds) | templates]
  end

  defp all_at_once(total, seconds) do
    at_once = %ManagedDeployments.DeploymentGroup{}.concurrent_updates

    %{
      key: "all_at_once",
      name: "All at once",
      brief: "Every device, #{at_once} at a time. No workflow.",
      detail: seconds && upcase_first(WorkflowBuilder.about(div(ceil(total / at_once) * seconds + 59, 60))),
      steps: []
    }
  end

  defp template_detail(steps, minutes) do
    length = "#{length(steps)} steps"
    signs_off? = Enum.any?(steps, &(WorkflowDraft.kind(&1) == :approval))

    case minutes do
      nil ->
        length

      minutes ->
        "#{length} · #{minutes |> Enum.reject(&is_nil/1) |> Enum.sum() |> WorkflowBuilder.about()}#{if signs_off?, do: " plus sign-off"}"
    end
  end

  # Each step's name and what it covers: devices for a step that updates
  # them, how long for a watch, nothing for sign-off.
  defp preview_steps(steps, counts) do
    counts = counts || List.duplicate(nil, length(steps))

    Enum.zip_with(steps, counts, fn step, count ->
      detail =
        case WorkflowDraft.kind(step) do
          :monitor -> WorkflowBuilder.short_duration(step["duration_minutes"])
          :approval -> nil
          _updates -> count && Fleet.delimited(count.devices)
        end

      %{name: step["name"], detail: detail}
    end)
  end

  defp picked_steps(options, rollout) do
    case Enum.find(options, &(&1.key == rollout)) do
      %{steps: steps} -> steps
      nil -> []
    end
  end

  defp matching_line(%{total: 1}), do: "device with no group matches today"
  defp matching_line(%{total: _total}), do: "devices with no group match today"

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp firmware_dropdown_options(firmwares) do
    firmwares
    |> Enum.sort_by(
      fn firmware ->
        case Version.parse(firmware.version) do
          {:ok, version} ->
            version

          :error ->
            %Version{major: 0, minor: 0, patch: 0}
        end
      end,
      {:desc, Version}
    )
    |> Enum.map(&[value: &1.id, key: firmware_display_name(&1)])
  end

  defp firmware_display_name(%Firmware{} = f) do
    "#{f.version} - #{f.uuid}"
  end
end
