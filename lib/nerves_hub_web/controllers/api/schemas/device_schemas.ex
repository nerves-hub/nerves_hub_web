defmodule NervesHubWeb.API.Schemas.DeviceSchemas do
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHubWeb.API.OpenAPI.SchemaHelpers
  alias NervesHubWeb.API.Schemas.DeviceSharedSecretSchemas.DeviceSharedSecretWithSecret
  alias OpenApiSpex.Schema

  require OpenApiSpex

  defmodule Device do
    require OpenApiSpex

    @connection_status_description """
    The device's connection state: `connecting` while its socket is open but not yet confirmed,
    `connected`, `disconnected`, or `not_seen` for a device with no recorded connection.
    """

    OpenApiSpex.schema(%{
      type: :object,
      properties: %{
        identifier: %Schema{type: :string},
        description: %Schema{type: :string, nullable: true},
        tags: %Schema{type: :array, items: %Schema{type: :string}, nullable: true},
        online: %Schema{
          type: :string,
          description: "The same value as `connection_status`. Despite its name it is not a boolean.",
          enum: ["connecting", "connected", "disconnected", "not_seen"],
          deprecated: true
        },
        connection_status: %Schema{
          type: :string,
          description: @connection_status_description,
          enum: ["connecting", "connected", "disconnected", "not_seen"]
        },
        sleep: %Schema{
          type: :object,
          nullable: true,
          description:
            "Set from when the device says it is going to sleep until it connects again, and null otherwise.",
          properties: %{
            state: %Schema{
              type: :string,
              description:
                "going_to_sleep: it said so and its connection has not closed yet. asleep: not yet past the overdue margin, or gave no time. overdue: later than it said by more than two minutes or a tenth of how long it slept, whichever is longer.",
              enum: ["going_to_sleep", "asleep", "overdue"]
            },
            mode: %Schema{type: :string, enum: ["deep", "light"]},
            expected_wake_at: %Schema{
              type: :string,
              format: :"date-time",
              nullable: true,
              description: "When the device said it would be back. Null when it gave no time."
            }
          }
        },
        firmware_metadata: %Schema{
          type: :object,
          nullable: true,
          properties: %{
            id: %Schema{type: :string, nullable: true},
            misc: %Schema{type: :string, nullable: true},
            uuid: %Schema{type: :string},
            author: %Schema{type: :string, nullable: true},
            product: %Schema{type: :string},
            version: %Schema{type: :string},
            platform: %Schema{type: :string},
            description: %Schema{type: :string, nullable: true},
            architecture: %Schema{type: :string},
            fwup_version: %Schema{type: :string, nullable: true},
            vcs_identifier: %Schema{type: :string, nullable: true}
          }
        },
        version: %Schema{
          type: :string,
          description: "The firmware version the device reports, or `unknown` when it hasn't reported one."
        },
        deployment_group: %Schema{
          type: :object,
          nullable: true,
          properties: %{
            name: %Schema{type: :string},
            is_active: %Schema{type: :boolean},
            firmware_uuid: %Schema{type: :string},
            firmware_version: %Schema{type: :string}
          }
        },
        updates_enabled: %Schema{
          type: :boolean,
          description: "Whether the device takes updates at all. False only when update_mode is off."
        },
        update_mode: %Schema{
          type: :string,
          description:
            "How the device receives firmware. automatic: pushed by its deployment group. device_managed: the device asks for updates itself. off: neither, only a manual push of firmware or a component version.",
          enum: ["off", "automatic", "device_managed"]
        },
        managed_updates_allowed: %Schema{
          type: :boolean,
          description: "Whether the device may move itself between automatic and device_managed."
        },
        updates_blocked_until: %Schema{
          type: :string,
          description: "Device penalty box expiration timestamp",
          format: :"date-time",
          nullable: true
        },
        org_name: %Schema{type: :string},
        product_name: %Schema{type: :string},
        last_communication: %Schema{
          type: :string,
          description: """
          When the device was last seen, written as `2050-04-20 00:33:09.123456Z` (a space rather
          than a `T`, so not strictly RFC 3339), or `never` for a device with no recorded
          connection.
          """,
          deprecated: true
        },
        deleted: %Schema{
          type: :boolean,
          description:
            "Whether the device has been deleted. A deleted device can be restored in the web UI until the instance removes it for good."
        }
      },
      example: %{
        "identifier" => "abc123",
        "description" => "A great device",
        "tags" => ["prod", "customerABC"],
        "online" => "connected",
        "connection_status" => "connected",
        "firmware_metadata" => %{
          "id" => "3f2264c3-cc52-2ba9-b77d-e441f8bb91b6",
          "misc" => "extra comments",
          "uuid" => "6fd2bbc8-52b8-4826-5c2a-189968d0de23",
          "author" => "",
          "product" => "AmazingProduct",
          "version" => "1.2.3",
          "platform" => "rpi5",
          "description" => "Prod Firmware",
          "architecture" => "arm",
          "fwup_version" => "1.10.1",
          "vcs_identifier" => ""
        },
        "version" => "1.2.3",
        "deployment_group" => %{
          "firmware_uuid" => "6fd2bbc8-52b8-4826-5c2a-189968d0de23",
          "firmware_version" => "1.2.3",
          "is_active" => true,
          "name" => "Prod Deployment"
        },
        "updates_enabled" => true,
        "update_mode" => "automatic",
        "managed_updates_allowed" => false,
        "updates_blocked_until" => nil,
        "org_name" => "BigCompany",
        "product_name" => "AmazingProduct",
        "last_communication" => "2050-04-20 00:33:09.123456Z",
        "deleted" => false
      }
    })
  end

  defmodule DeviceResponse do
    OpenApiSpex.schema(%{
      description: "Response schema for a single Device",
      type: :object,
      properties: %{
        data: Device
      },
      example: %{"data" => Device.schema().example}
    })
  end

  defmodule DeviceCreateResponse do
    OpenApiSpex.schema(%{
      description: "Response schema for a created Device",
      type: :object,
      properties: %{
        data: %Schema{
          allOf: [
            Device,
            %Schema{
              type: :object,
              properties: %{
                shared_secret: %Schema{
                  allOf: [DeviceSharedSecretWithSecret],
                  description: "Only present when the device was created with `shared_secret: true`"
                }
              }
            }
          ]
        }
      },
      example:
        put_in(
          DeviceResponse.schema().example,
          ["data", "shared_secret"],
          DeviceSharedSecretWithSecret.schema().example
        )
    })
  end

  defmodule DeviceListResponse do
    OpenApiSpex.schema(%{
      description: "Response schema for multiple Devices",
      type: :object,
      properties: %{
        data: %Schema{
          description: "The Device schema",
          type: :array,
          items: Device
        },
        pagination: SchemaHelpers.pagination_meta()
      },
      example: %{
        "data" => [
          Device.schema().example,
          Map.merge(Device.schema().example, %{
            "identifier" => "def456",
            "description" => "Another great device",
            "tags" => ["prod", "customerDEF"],
            "online" => "not_seen",
            "connection_status" => "not_seen",
            "deployment_group" => nil,
            "last_communication" => "never"
          })
        ],
        "pagination" => %{
          "page_number" => 1,
          "page_size" => 10,
          "total_pages" => 1,
          "total_entries" => 2
        }
      }
    })
  end

  defmodule DeviceBulkImport do
    OpenApiSpex.schema(%{
      description: """
      POST body for bulk creating Devices: the manifest's JSON array of entries, as the manifest
      file holds it. Each entry's shape is set by the manifest's format; see the Microchip Trust
      and Go Manifest documentation.
      """,
      type: :array,
      items: %Schema{type: :object},
      example: [
        %{
          "header" => %{"uniqueId" => "SN1234"},
          "payload" => "<base64url-encoded JWS payload>",
          "protected" => "<base64url-encoded JWS header>",
          "signature" => "<base64url-encoded signature>"
        }
      ]
    })
  end

  # The fields a request may set on a device, shared by the create and update
  # bodies: what `Device.create_changeset/2` casts, and `managed_updates_allowed`,
  # which the controller sets through `Updates.set_managed_updates_allowed/3`. An
  # update saves `update_mode` through `Updates.save_update_mode/3`, not
  # `Device.update_changeset/2`. Anything else in a body is ignored.
  defmodule DeviceSettings do
    @moduledoc false

    def properties() do
      %{
        description: %Schema{type: :string},
        tags: %Schema{
          description: "A list of tags, or one comma-separated string of them. A tag cannot contain spaces.",
          oneOf: [
            %Schema{type: :array, items: %Schema{type: :string}},
            %Schema{type: :string}
          ]
        },
        update_mode: %Schema{
          type: :string,
          description:
            "How the device receives firmware. automatic: pushed by its deployment group. device_managed: the device asks for updates itself. off: neither, only a manual push of firmware or a component version.",
          enum: ["off", "automatic", "device_managed"]
        },
        connecting_code: %Schema{
          type: :string,
          description:
            "Elixir code the device runs on its console each time it connects, after any from its deployment group and release."
        },
        managed_updates_allowed: %Schema{
          type: :boolean,
          description:
            "Whether the device may move itself between automatic and device_managed. A new device starts with its product's default when this isn't given. Each time it is set to a value the device doesn't already have, that is recorded in the audit log. Taking it away does not move a device that is already device_managed; set update_mode for that."
        }
      }
    end
  end

  defmodule DeviceCreationRequest do
    OpenApiSpex.schema(%{
      description: """
      POST body for creating a Device in the product in the path. Fields not listed here are ignored.

      The device's fields are also read from the top level of the body when it has no `device` object.
      """,
      type: :object,
      properties: %{
        device: %Schema{
          type: :object,
          properties: Map.put(DeviceSettings.properties(), :identifier, %Schema{type: :string}),
          required: [:identifier]
        },
        shared_secret: %Schema{
          type: :boolean,
          description:
            "Also create the device's own shared secret, in the same transaction. The key and secret are returned as `data.shared_secret`, the only time the secret is returned. When device shared secrets are not enabled on this platform, the request is refused and no device is created."
        }
      },
      example: %{
        "device" => %{
          "identifier" => "abc123",
          "description" => "Example Device",
          "tags" => ["prod", "customerJNK"],
          "update_mode" => "automatic",
          "managed_updates_allowed" => true
        }
      }
    })
  end

  defmodule DeviceUpdateRequest do
    OpenApiSpex.schema(%{
      description: """
      PUT body for updating a Device. Only the fields given are changed, and fields not listed here are ignored.

      The device's fields are also read from the top level of the body when it has no `device` object.
      """,
      type: :object,
      properties: %{
        device: %Schema{
          type: :object,
          properties:
            Map.update!(DeviceSettings.properties(), :update_mode, fn schema ->
              %{
                schema
                | description:
                    schema.description <>
                      " A change is recorded in the audit log. A device moved to automatic is considered by its deployment group straight away, rather than when it next connects."
              }
            end)
        }
      },
      example: %{
        "device" => %{
          "description" => "Example Device",
          "tags" => ["prod", "customerJNK"],
          "update_mode" => "device_managed",
          "managed_updates_allowed" => true
        }
      }
    })
  end

  defmodule DeviceCodeRequest do
    OpenApiSpex.schema(%{
      description: "POST body for sending Elixir code to a Device's console",
      type: :object,
      properties: %{
        code: %Schema{type: :string, description: "Elixir code to execute"}
      },
      required: [:code],
      example: %{
        "code" => "NervesHub.version()"
      }
    })
  end

  defmodule DeviceUpgradeRequest do
    OpenApiSpex.schema(%{
      description: "POST body for upgrading a Device to a specific Firmware",
      type: :object,
      properties: %{
        uuid: %Schema{type: :string, description: "Target firmware UUID", format: :uuid}
      },
      required: [:uuid],
      example: %{
        "uuid" => "d9f8c63a-1234-5678-abcd-ef0123456789"
      }
    })
  end

  defmodule DeviceComponentUpdate do
    OpenApiSpex.schema(%{
      title: "DeviceComponentUpdate",
      description: "How one update to a Device's component is going",
      type: :object,
      properties: %{
        key: %Schema{type: :string, description: "What it updates, a key of versions"},
        version: %Schema{type: :string},
        label: %Schema{
          type: :string,
          nullable: true,
          description: "The artifact's label: for a container image, usually its tag"
        },
        state: %Schema{
          type: :string,
          enum: Enum.map([:pending] ++ ComponentStatus.statuses() ++ [:unconfirmed], &Atom.to_string/1),
          description: "pending: the Device hasn't said anything about it yet"
        },
        progress: %Schema{type: :integer, nullable: true, description: "Percent of the current state"},
        reason: %Schema{
          type: :string,
          nullable: true,
          enum: Enum.map(ComponentStatus.reasons(), &Atom.to_string/1) ++ [nil],
          description: "Why it is retrying or failed"
        },
        detail: %Schema{type: :string, nullable: true, description: "The Device's own words on the state"}
      },
      required: [:key, :version, :label, :state, :progress, :reason, :detail],
      example: %{
        "key" => "firmware",
        "version" => "2.3.0",
        "label" => nil,
        "state" => "failed",
        "progress" => nil,
        "reason" => "rolled_back",
        "detail" => "didn't start"
      }
    })
  end

  defmodule DeviceComponent do
    OpenApiSpex.schema(%{
      title: "DeviceComponent",
      description: "One thing a Device is connected to, as it last reported it",
      type: :object,
      properties: %{
        namespace: %Schema{type: :string, description: "The kind of component, such as zigbee or container"},
        vendor: %Schema{type: :string},
        model: %Schema{type: :string},
        serial: %Schema{type: :string, description: "Identifies it on the Device, within its namespace"},
        name: %Schema{type: :string, nullable: true},
        status: %Schema{type: :string, enum: ["working", "missing"]},
        versions: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description: "The version of each thing it holds"
        },
        state: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description: "The named values it last reported"
        },
        updates: %Schema{
          type: :array,
          description:
            "The updates it is due that aren't done, from its deployment group's current release or sent by hand. An update that is done isn't listed: versions holds its version.",
          items: DeviceComponentUpdate
        }
      },
      required: [:namespace, :vendor, :model, :serial, :name, :status, :versions, :state, :updates],
      example: %{
        "namespace" => "zwave",
        "vendor" => "0129",
        "model" => "lock",
        "serial" => "0x1a",
        "name" => "Dock door",
        "status" => "working",
        "versions" => %{"firmware" => "2.2.1"},
        "state" => %{"door" => "closed"},
        "updates" => [DeviceComponentUpdate.schema().example]
      }
    })
  end

  defmodule DeviceComponentsResponse do
    OpenApiSpex.schema(%{
      title: "DeviceComponentsResponse",
      description: "A Device's components",
      type: :object,
      properties: %{data: %Schema{type: :array, items: DeviceComponent}},
      required: [:data],
      example: %{"data" => [DeviceComponent.schema().example]}
    })
  end

  defmodule DeviceComponentVersionRequest do
    OpenApiSpex.schema(%{
      description: "POST body for sending a Device one component artifact by hand",
      type: :object,
      properties: %{
        uuid: %Schema{type: :string, description: "Component artifact UUID", format: :uuid}
      },
      required: [:uuid],
      example: %{
        "uuid" => "5b1c8a52-6f0d-4a8e-9c3e-2f7d1e4b9a60"
      }
    })
  end
end
