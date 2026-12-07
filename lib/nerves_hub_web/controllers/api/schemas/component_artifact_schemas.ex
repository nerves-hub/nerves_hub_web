defmodule NervesHubWeb.API.Schemas.ComponentArtifactSchemas do
  @moduledoc false
  alias OpenApiSpex.Schema

  require OpenApiSpex

  defmodule ComponentArtifact do
    OpenApiSpex.schema(%{
      description: """
      What a product's components can be updated to: one version of one `versions` key of one component \
      model. Every format but `image_reference` is a file NervesHub hosts; an `image_reference` is a \
      container image devices pull from its registry.
      """,
      type: :object,
      properties: %{
        uuid: %Schema{type: :string, format: :uuid},
        namespace: %Schema{type: :string, description: "The model's namespace, as its components report it"},
        vendor: %Schema{type: :string, description: "The model's vendor, as its components report it"},
        model: %Schema{type: :string, description: "The model, as its components report it"},
        key: %Schema{type: :string, description: "The `versions` key it fills, such as `firmware`"},
        version: %Schema{
          type: :string,
          description: "What a component reports under `key` once it runs it, compared exactly"
        },
        alternate_versions: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description:
            "Other versions that count as running it: for a container image, the other digests a runtime may report"
        },
        label: %Schema{type: :string, nullable: true, description: "What the web UI shows in place of the version"},
        notes: %Schema{type: :string, nullable: true},
        format: %Schema{
          type: :string,
          enum: ["uf2", "zigbee_ota", "binary", "docker_archive", "image_reference"]
        },
        reference: %Schema{
          type: :string,
          nullable: true,
          description: "For an `image_reference`, the image pinned by digest; otherwise null"
        },
        filename: %Schema{type: :string, nullable: true, description: "Null for an `image_reference`"},
        size: %Schema{
          type: :integer,
          nullable: true,
          description: "Size in bytes. For an `image_reference`, the most a device downloads, when known"
        },
        sha256: %Schema{
          type: :string,
          nullable: true,
          description: "The file's SHA-256, in hex. Null for an `image_reference`"
        },
        inserted_at: %Schema{type: :string, format: :"date-time", description: "When it was added"}
      },
      example: %{
        "uuid" => "6f1c2a4e-8b3d-4c5e-9f7a-1b2c3d4e5f60",
        "namespace" => "zigbee",
        "vendor" => "1286",
        "model" => "SNZB-02D",
        "key" => "firmware",
        "version" => "0x00001006",
        "alternate_versions" => [],
        "label" => "1.0.6",
        "notes" => nil,
        "format" => "zigbee_ota",
        "reference" => nil,
        "filename" => "SNZB-02D-1006.ota",
        "size" => 249_856,
        "sha256" => "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
        "inserted_at" => "2026-11-20T14:05:11.000000Z"
      }
    })
  end

  defmodule ComponentArtifactListResponse do
    OpenApiSpex.schema(%{
      description: "A product's component artifacts",
      type: :object,
      properties: %{
        data: %Schema{type: :array, items: ComponentArtifact}
      }
    })
  end

  defmodule ReleaseComponentArtifact do
    OpenApiSpex.schema(%{
      description: "A component artifact a release carries",
      type: :object,
      properties: %{
        uuid: %Schema{type: :string, format: :uuid},
        namespace: %Schema{type: :string},
        vendor: %Schema{type: :string},
        model: %Schema{type: :string},
        key: %Schema{type: :string, description: "The `versions` key it fills"},
        version: %Schema{type: :string},
        label: %Schema{type: :string, nullable: true}
      },
      example: %{
        "uuid" => "6f1c2a4e-8b3d-4c5e-9f7a-1b2c3d4e5f60",
        "namespace" => "zigbee",
        "vendor" => "1286",
        "model" => "SNZB-02D",
        "key" => "firmware",
        "version" => "0x00001006",
        "label" => "1.0.6"
      }
    })
  end
end
