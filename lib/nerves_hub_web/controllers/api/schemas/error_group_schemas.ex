defmodule NervesHubWeb.API.Schemas.ErrorGroupSchemas do
  alias __MODULE__.Parts
  alias OpenApiSpex.Schema

  require OpenApiSpex

  # What the schemas below share. A module of its own: a nested module sees
  # neither the attributes nor the functions of the one still being compiled.
  defmodule Parts do
    @moduledoc false

    def nullable_string() do
      %Schema{type: :string, nullable: true}
    end

    def timestamp() do
      %Schema{type: :string, format: :"date-time"}
    end

    def nullable_timestamp() do
      %Schema{type: :string, format: :"date-time", nullable: true}
    end

    def firmware() do
      %Schema{
        type: :object,
        nullable: true,
        description: "The firmware a report named. `version` is null when the product has no firmware with that UUID",
        properties: %{uuid: %Schema{type: :string}, version: nullable_string()}
      }
    end

    def group_properties() do
      %{
        id: %Schema{type: :integer},
        status: %Schema{type: :string, enum: ["unresolved", "resolved", "muted"]},
        kind: %Schema{type: :string, description: "The class of the error, as the device named it"},
        source: %Schema{type: :string, description: "How the device came by it, such as `logger`"},
        reason: %Schema{type: :string},
        top_frame: %Schema{
          type: :object,
          description: "The innermost frame of the first occurrence. Every field is null when it had no frames",
          properties: %{
            module: nullable_string(),
            function: nullable_string(),
            file: nullable_string(),
            line: %Schema{type: :integer, nullable: true}
          }
        },
        occurrence_count: %Schema{type: :integer, description: "Every occurrence ever, including those no longer kept"},
        first_seen_at: timestamp(),
        last_seen_at: timestamp(),
        first_seen_firmware: firmware(),
        last_seen_firmware: firmware(),
        resolved_at: nullable_timestamp(),
        resolved_in_firmware_uuid: nullable_string(),
        regressed_at: %Schema{
          type: :string,
          format: :"date-time",
          nullable: true,
          description: "When a resolved error happened again"
        },
        muted_at: nullable_timestamp()
      }
    end

    def group_example() do
      %{
        "id" => 12,
        "status" => "unresolved",
        "kind" => "reset",
        "source" => "manual",
        "reason" => "esp_rst_panic",
        "top_frame" => %{"module" => nil, "function" => nil, "file" => nil, "line" => nil},
        "occurrence_count" => 3,
        "first_seen_at" => "2026-08-16T09:14:00.123456Z",
        "last_seen_at" => "2026-08-18T11:02:31.000000Z",
        "first_seen_firmware" => %{"uuid" => "d9f8c63a-1234-5678-abcd-ef0123456789", "version" => "1.2.0"},
        "last_seen_firmware" => %{"uuid" => "d9f8c63a-1234-5678-abcd-ef0123456789", "version" => "1.2.0"},
        "resolved_at" => nil,
        "resolved_in_firmware_uuid" => nil,
        "regressed_at" => nil,
        "muted_at" => nil
      }
    end

    def occurrence_example() do
      %{
        "timestamp" => "2026-08-18T11:02:31.000000Z",
        "device_identifier" => "abc123",
        "kind" => "error",
        "source" => "logger",
        "reason" => "** (RuntimeError) boom",
        "message" => "CRASH REPORT",
        "frames" => [%{"module" => "MyApp.Worker", "function" => "run/0", "file" => "worker.ex", "line" => 3}],
        "context" => %{"free_heap" => "42000"},
        "firmware" => %{"uuid" => "d9f8c63a-1234-5678-abcd-ef0123456789", "version" => "1.2.0"},
        "truncated" => false
      }
    end

    def affected_example() do
      %{
        "identifier" => "abc123",
        "occurrence_count" => 3,
        "last_seen_at" => "2026-08-18T11:02:31.000000Z"
      }
    end
  end

  defmodule ErrorGroup do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      description: "One distinct error of a product",
      type: :object,
      properties: Parts.group_properties(),
      example: Parts.group_example()
    })
  end

  defmodule ErrorOccurrence do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      description: "One occurrence of an error on one device",
      type: :object,
      nullable: true,
      properties: %{
        timestamp: Parts.timestamp(),
        device_identifier: %Schema{
          type: :string,
          nullable: true,
          description: "Null when the device is no longer in the product"
        },
        kind: %Schema{type: :string},
        source: %Schema{type: :string},
        reason: %Schema{type: :string},
        message: %Schema{type: :string},
        frames: %Schema{
          type: :array,
          description: "The stacktrace, innermost first, as the device sent it",
          items: %Schema{type: :object, additionalProperties: true}
        },
        context: %Schema{
          type: :object,
          description: "What the device said about its own state",
          additionalProperties: %Schema{type: :string}
        },
        firmware: Parts.firmware(),
        truncated: %Schema{type: :boolean, description: "Whether the stored report is only part of what was sent"}
      },
      example: Parts.occurrence_example()
    })
  end

  defmodule ErrorGroupDetail do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      description: "One error, the devices it was seen on and its latest occurrence",
      type: :object,
      properties:
        Map.merge(Parts.group_properties(), %{
          affected_device_count: %Schema{type: :integer, description: "Distinct devices among the kept occurrences"},
          affected_devices: %Schema{
            type: :array,
            description: "Most recently seen first",
            items: %Schema{
              type: :object,
              properties: %{
                identifier: %Schema{type: :string},
                occurrence_count: %Schema{type: :integer},
                last_seen_at: Parts.timestamp()
              }
            }
          },
          latest_occurrence: ErrorOccurrence
        }),
      example:
        Map.merge(Parts.group_example(), %{
          "affected_device_count" => 1,
          "affected_devices" => [Parts.affected_example()],
          "latest_occurrence" => Parts.occurrence_example()
        })
    })
  end

  defmodule ErrorGroupListResponse do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      description: "Error list response",
      type: :object,
      properties: %{
        data: %Schema{type: :array, items: ErrorGroup},
        pagination: %Schema{
          type: :object,
          properties: %{
            page_number: %Schema{type: :integer},
            page_size: %Schema{type: :integer},
            total_entries: %Schema{type: :integer},
            total_pages: %Schema{type: :integer}
          }
        }
      },
      example: %{
        "data" => [Parts.group_example()],
        "pagination" => %{"page_number" => 1, "page_size" => 25, "total_entries" => 1, "total_pages" => 1}
      }
    })
  end

  defmodule ErrorGroupResponse do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      description: "Error response",
      type: :object,
      properties: %{data: ErrorGroupDetail}
    })
  end

  defmodule ErrorOccurrenceListResponse do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      description: "Error occurrence list response",
      type: :object,
      properties: %{data: %Schema{type: :array, items: ErrorOccurrence}},
      example: %{"data" => [Parts.occurrence_example()]}
    })
  end
end
