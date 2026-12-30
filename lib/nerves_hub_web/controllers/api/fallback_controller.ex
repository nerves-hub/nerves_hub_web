defmodule NervesHubWeb.API.FallbackController do
  @moduledoc """
  Translates controller action results into valid `Plug.Conn` responses.

  See `Phoenix.Controller.action_fallback/1` for more details.
  """
  use NervesHubWeb, :api_controller

  alias NervesHub.Branding
  alias NervesHub.Firmwares.UpdateTool
  alias NervesHub.Webhooks
  alias NervesHubWeb.API.ChangesetJSON
  alias NervesHubWeb.API.ErrorJSON
  alias NervesHubWeb.Helpers.FirmwareDeletion

  require Logger

  def call(conn, {:error, %Ecto.Changeset{} = changeset}) do
    conn
    |> put_status_from_changeset(changeset)
    |> put_view(ChangesetJSON)
    |> render(:error, changeset: changeset)
  end

  def call(conn, {:error, {:blocked, blockers}}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{reason: FirmwareDeletion.blockers_message(blockers)})
  end

  def call(conn, {:error, {:product_mismatch, declared, expected}}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason: "This firmware is built for the product #{inspect(declared)}, but was uploaded to #{inspect(expected)}."
    })
  end

  def call(conn, {:error, {:update_tool_not_allowed, tool, product}}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason:
        "The product #{inspect(product)} does not accept #{tool} firmware. " <>
          "An organization owner can enable it in the product's settings."
    })
  end

  def call(conn, {:error, {:unsettable_product_params, params}}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason:
        "These fields cannot be set on a product: #{Enum.map_join(params, ", ", &inspect/1)}. " <>
          "A product cannot be renamed; its name identifies it in every URL."
    })
  end

  def call(conn, {:error, {:fwup_too_old, required, installed}}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason:
        "This firmware requires fwup #{required} or newer, and #{platform()} has fwup #{installed}. " <>
          "Please contact support to have #{platform()}'s fwup updated."
    })
  end

  def call(conn, {:error, :invalid_signature}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason: "The signature does not match any of this organization's signing keys, or the file is corrupt."
    })
  end

  def call(conn, {:error, :no_public_keys}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{reason: "This organization has no signing keys. Register one before uploading."})
  end

  def call(conn, {:error, :invalid_fwup_file}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{reason: "The file is not a readable fwup archive."})
  end

  def call(conn, {:error, :invalid_metadata}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason: "The file's metadata must include meta-product, meta-platform, meta-architecture and meta-version."
    })
  end

  def call(conn, {:error, :firmware_not_signed}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason:
        "This ESP-IDF image is not signed. Sign it with `espsecure.py sign_data --version 2` and register the matching public key against your organization, or allow unsigned images in this product's settings."
    })
  end

  def call(conn, {:error, :esp_idf_ecdsa_signatures_not_supported}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason:
        "This ESP-IDF image is signed with ECDSA. #{platform()} can only verify RSA-3072 Secure Boot v2 signatures at present."
    })
  end

  def call(conn, {:error, :unknown_signature_block_version}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{reason: "This ESP-IDF image carries a signature block #{platform()} does not recognise."})
  end

  def call(conn, {:error, :signature_block_corrupt}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason: "The signature block on this ESP-IDF image failed its checksum — the file is likely damaged in transit."
    })
  end

  def call(conn, {:error, {:openssl_failed, status, output}}) do
    # openssl's own message is the only thing that explains this one, and it is
    # not something to hand to an API caller — so it goes to the log and the
    # response says where to look.
    Logger.error("openssl rejected a RAUC bundle (exit #{status}): #{output}")

    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason:
        "#{platform()} could not verify this RAUC bundle: openssl exited #{status}. " <>
          "If the bundle is not corrupt, the server log has openssl's own message."
    })
  end

  def call(conn, {:error, {:temp_dir_unavailable, reason}}) do
    Logger.error("could not create a temporary directory to verify a RAUC bundle: #{inspect(reason)}")

    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason:
        "#{platform()} could not create a temporary directory to verify this bundle. " <>
          "This is a server problem rather than something wrong with the bundle."
    })
  end

  def call(conn, {:error, :unrecognised_firmware_format}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason: "Unrecognised firmware format. This instance accepts #{UpdateTool.accepted_formats()}."
    })
  end

  def call(conn, {:error, {:invalid_version, raw}}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason:
        "Firmware version #{inspect(raw)} is not a valid semantic version. For ESP-IDF, set PROJECT_VER in your CMakeLists.txt to something like \"1.2.3\"."
    })
  end

  def call(conn, {:error, {:invalid_query_param, reason}}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{reason: reason})
  end

  def call(conn, {:error, {:analytics_not_enabled, reason}}) do
    conn
    |> put_status(:not_implemented)
    |> put_view(ErrorJSON)
    |> render(:"501", %{reason: reason})
  end

  def call(conn, {:error, :analytics_not_enabled}) do
    conn
    |> put_status(:not_implemented)
    |> put_view(ErrorJSON)
    |> render(:"501", %{
      reason:
        "This platform has no analytics database configured, so device logs are not stored. " <>
          "Contact your Ops team for more information."
    })
  end

  def call(conn, {:error, :shared_secrets_not_enabled}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason:
        "Device shared secrets are not enabled on this platform, so a device could not connect with one. " <>
          "Contact your Ops team for more information."
    })
  end

  # Validation done without a changeset, such as a device manifest that can't
  # be read: each problem is keyed by where it is, such as `entries[3].payload`,
  # as a changeset's errors are keyed by field.
  def call(conn, {:error, {reason, problems}})
      when reason in [:invalid_manifest, :invalid_params] and is_list(problems) do
    errors = Enum.group_by(problems, &elem(&1, 0), &elem(&1, 1))

    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ChangesetJSON)
    |> render(:error, errors: errors)
  end

  def call(conn, {:error, {:payload_too_large, reason}}) do
    conn
    |> put_status(:request_entity_too_large)
    |> put_view(ErrorJSON)
    |> render(:"413", %{reason: reason})
  end

  def call(conn, {:error, {_key, message}}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ChangesetJSON)
    |> render(:error, message: message)
  end

  def call(conn, {:error, :not_found}) do
    conn
    |> put_status(:not_found)
    |> put_view(ErrorJSON)
    |> render(:"404")
  end

  def call(conn, {:error, :org_user_not_found}) do
    conn
    |> put_status(422)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason: "A user with that email address could not be found, you may need to invite them instead."
    })
  end

  def call(conn, {:error, :org_user_exists}) do
    conn
    |> put_status(422)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason: "A user with that email address already exists, please use the add user api endpoint."
    })
  end

  def call(conn, {:error, :claimed_elsewhere}) do
    # Deliberately does not say where. Whether another organization holds a key
    # is that organization's business, and this must not become a way to probe
    # for which keys are in use.
    conn
    |> put_status(:conflict)
    |> put_view(ErrorJSON)
    |> render(:"409", %{
      reason:
        "That endpoint id is already registered. If it belongs to one of your devices, " <>
          "it will be claimed the next time that device connects."
    })
  end

  def call(conn, {:error, :already_updating}) do
    conn
    |> put_status(:conflict)
    |> put_view(ErrorJSON)
    |> render(:"409", %{
      reason: "The device is already updating. Wait for that update to finish before sending another."
    })
  end

  def call(conn, {:error, :no_component}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(ErrorJSON)
    |> render(:"422", %{reason: "The device has no component of this artifact's model."})
  end

  def call(conn, {:error, :invalid_member}) do
    conn
    |> put_status(422)
    |> put_view(ErrorJSON)
    |> render(:"422", %{reason: "That email address does not belong to a member of this organization."})
  end

  def call(conn, {:error, :unknown_owner}) do
    conn
    |> put_status(422)
    |> put_view(ErrorJSON)
    |> render(:"422", %{reason: "owner must be one of: device, user, none."})
  end

  def call(conn, {:error, :unsupported_service}) do
    conn
    |> put_status(422)
    |> put_view(ErrorJSON)
    |> render(:"422", %{reason: "That is not a service #{platform()} knows about."})
  end

  def call(conn, {:error, :too_many_webhooks}) do
    conn
    |> put_status(422)
    |> put_view(ErrorJSON)
    |> render(:"422", %{
      reason: "An organization can have at most #{Webhooks.max_webhooks_per_org()} webhooks. Delete one to add another."
    })
  end

  def call(conn, {:error, :authentication_failed}) do
    conn
    |> put_status(401)
    |> put_view(ErrorJSON)
    |> render(:"401", %{reason: "Authentication failed, please check your username and password and try again."})
  end

  def call(conn, {:error, :email_not_confirmed}) do
    conn
    |> put_status(401)
    |> put_view(ErrorJSON)
    |> render(:"401", %{
      reason: "Confirm your email address before signing in. Signing in on the web sends a new confirmation link."
    })
  end

  def call(conn, {:error, :two_factor_required}) do
    conn
    |> put_status(401)
    |> put_view(ErrorJSON)
    |> render(:"401", %{
      reason:
        "This account has two-factor authentication on, so it can't sign in with only a password. " <>
          "Sign in through the browser, as the CLI's login command does, or use an access token."
    })
  end

  def call(conn, {:error, reason}) when is_binary(reason) or is_atom(reason) do
    conn
    |> put_status(500)
    |> put_view(ErrorJSON)
    |> render(:"500", %{reason: to_string(reason)})
  end

  def call(conn, {:error, reason}) do
    conn
    |> put_status(500)
    |> put_view(ErrorJSON)
    |> render(:"500", %{reason: reason})
  end

  def call(conn, :error) do
    conn
    |> put_status(400)
    |> put_view(ErrorJSON)
    |> render(:"400", %{reason: "An unknown error occurred, please check the request."})
  end

  defp put_status_from_changeset(conn, changeset) do
    status = status_from_changeset_errors(changeset.errors)
    put_status(conn, status)
  end

  defp status_from_changeset_errors([{error, _} | _]) when error in [:deployment_groups, :firmwares, :devices],
    do: :conflict

  # An invalid changeset can have no errors of its own when they are all on a
  # nested changeset, such as the JITP cast onto a CA certificate.
  defp status_from_changeset_errors(_errors), do: :unprocessable_entity

  defp platform(), do: Branding.friendly_platform_name()
end
