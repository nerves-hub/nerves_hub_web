defmodule NervesHubWeb.Components.ComponentPages do
  @moduledoc """
  What the product's Components page, a component model's page, the upload
  dialog and a device's page share: the path to a model's page, the versions an
  update takes a component from and to as a person reads them, why one failed,
  and, to show how many components are which, a thin bar split into segments and
  a share written as a percentage.
  """
  use Phoenix.Component
  use NervesHubWeb, :verified_routes

  import NervesHubWeb.Components.Fleet, only: [delimited: 1, count_noun: 3]

  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHub.Devices.DeviceComponent

  @doc """
  A digest cut to its first eight and last four characters,
  `sha256:9f2c6e1d…4b07`, for where the whole of it won't fit.

  Anything that isn't a digest is left as it is.
  """
  @spec short_digest(String.t()) :: String.t()
  @spec short_digest(nil) :: nil
  def short_digest(<<"sha256:", hex::binary-size(64)>>),
    do: "sha256:" <> binary_part(hex, 0, 8) <> "…" <> binary_part(hex, 60, 4)

  def short_digest(digest), do: digest

  @doc """
  Whether `artifact` updates the version a person reads as `component`'s: its
  `firmware`, or a container's `image`. An image fills one of a container's
  digests, and its tag goes with them.
  """
  @spec main_version?(DeviceComponent.t(), ComponentArtifact.t()) :: boolean()
  def main_version?(component, artifact),
    do: ComponentArtifact.image?(artifact) or artifact.key == DeviceComponent.version_key(component.namespace)

  @doc """
  The version `component` reports of what `artifact` updates, as a person
  reads it, or `nil` when it reports none: "2.6.0" for a container an image is
  sent to, not its digest.
  """
  @spec current_version(DeviceComponent.t(), ComponentArtifact.t()) :: String.t() | nil
  def current_version(component, artifact) do
    if main_version?(component, artifact),
      do: component |> DeviceComponent.version() |> short_digest(),
      else: component.versions |> Map.get(artifact.key) |> short_digest()
  end

  @doc "The version `artifact` brings, as a person reads it: its label, else its version."
  @spec new_version(ComponentArtifact.t()) :: String.t()
  def new_version(artifact), do: artifact |> ComponentArtifact.display_version() |> short_digest()

  @doc """
  What went wrong with an update, as the device said or as the next snapshot
  showed: "Rolled back: health check failed after 90 s", or "Installed, then
  still reported 1.4.2".
  """
  @spec failure_text(ComponentStatus.t()) :: String.t()
  def failure_text(%ComponentStatus{reported_version: reported}) when is_binary(reported),
    do: "Installed, then still reported #{short_digest(reported)}"

  def failure_text(%ComponentStatus{reason: reason, detail: detail}) when is_binary(detail),
    do: "#{reason_label(reason)}: #{detail}"

  def failure_text(%ComponentStatus{reason: reason}), do: reason_label(reason)

  @doc "A reason a device gives for `retrying` or `failed`, as a person reads it."
  @spec reason_label(ComponentStatus.reason() | nil) :: String.t()
  def reason_label(:not_applicable), do: "Can't take this file"
  def reason_label(:download_failed), do: "Couldn't download it"
  def reason_label(:checksum_mismatch), do: "Checksum mismatch"
  def reason_label(:rejected), do: "The component refused it"
  def reason_label(:install_failed), do: "Install failed"
  def reason_label(:rolled_back), do: "Rolled back"
  def reason_label(:unreachable), do: "Stopped answering"
  def reason_label(:cancelled), do: "Cancelled"
  def reason_label(:interrupted), do: "Interrupted"
  def reason_label(_reason), do: "Failed"

  @doc "The path to `model`'s page in `scope`'s product."
  @spec model_path(map(), NervesHub.ComponentArtifacts.model()) :: String.t()
  def model_path(scope, model),
    do: ~p"/org/#{scope.org}/#{scope.product}/components/#{model.namespace}/#{model.vendor}/#{model.model}"

  @doc """
  A bar 6px tall, split into `segments` in order, each as wide as its share
  of `total`. A segment with no count is left out.
  """
  attr(:segments, :list, required: true, doc: "`{count, class}`, in order")
  attr(:total, :integer, required: true)

  def bar(assigns) do
    ~H"""
    <div class="flex h-1.5 w-full gap-0.5 overflow-clip rounded-full bg-surface-muted" aria-hidden="true">
      <div :for={{count, class} <- @segments} :if={count > 0} class={["h-full shrink-0", class]} style={"width: #{count / @total * 100}%"}></div>
    </div>
    """
  end

  @doc """
  `part` as a percentage of `whole`, to one decimal place where it needs one,
  and never 100% for a part short of the whole.
  """
  @spec percent(non_neg_integer(), non_neg_integer()) :: String.t()
  def percent(_part, 0), do: "0%"

  def percent(part, whole) do
    case part / whole * 100 do
      share when share >= 99.95 and part < whole -> "99.9%"
      share when share == trunc(share) -> "#{trunc(share)}%"
      share -> "#{:erlang.float_to_binary(share, decimals: 1) |> String.trim_trailing(".0")}%"
    end
  end

  @doc """
  How a model's components are spread over devices: one on each device, or
  how many devices they're on.
  """
  @spec spread(%{:count => non_neg_integer(), :devices => non_neg_integer(), optional(atom()) => any()}) :: String.t()
  def spread(%{count: count, devices: devices}) when count == devices,
    do: "one on #{if devices == 1, do: "1 device", else: "each of #{delimited(devices)} devices"}"

  def spread(%{devices: devices}), do: "on #{count_noun(devices, "device", "devices")}"
end
