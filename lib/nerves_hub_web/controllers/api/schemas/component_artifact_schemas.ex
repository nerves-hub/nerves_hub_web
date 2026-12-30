defmodule NervesHubWeb.API.Schemas.ComponentArtifactSchemas do
  @moduledoc false
  alias NervesHubWeb.API.Schemas.ErrorSchemas.ChangesetErrorResponse
  alias NervesHubWeb.API.Schemas.ErrorSchemas.ErrorResponse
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

  defmodule ComponentArtifactResponse do
    OpenApiSpex.schema(%{
      description: "A component artifact",
      type: :object,
      properties: %{
        data: ComponentArtifact
      }
    })
  end

  defmodule ComponentArtifactUploadRequest do
    OpenApiSpex.schema(%{
      title: "ComponentArtifactUploadRequest",
      description: "A component artifact's file and the model it's for, sent as a multipart form",
      type: :object,
      required: [:file, :namespace, :vendor, :model],
      properties: %{
        file: %Schema{type: :string, format: :binary},
        namespace: %Schema{type: :string, description: "The model's namespace, as its components report it"},
        vendor: %Schema{type: :string, description: "The model's vendor, as its components report it"},
        model: %Schema{type: :string, description: "The model, as its components report it"},
        key: %Schema{
          type: :string,
          default: "firmware",
          description: "The `versions` key it fills. A Zigbee OTA file and an image archive decide their own"
        },
        version: %Schema{
          type: :string,
          description:
            "What a component reports under `key` once it runs the file. Required unless the file is a Zigbee OTA file, which defaults to its header's file version, or an image archive, which always uses its digest"
        },
        label: %Schema{
          type: :string,
          description: "Shown in place of the version. Defaults to an image archive's tag"
        },
        notes: %Schema{type: :string}
      }
    })
  end

  defmodule ComponentArtifactUploadErrorResponse do
    OpenApiSpex.schema(%{
      description: """
      Not stored. Validation failures (no version, or one already uploaded) are
      keyed by field. A file that can't be read, or isn't for the model,
      carries a single `detail` message instead.
      """,
      type: :object,
      anyOf: [ChangesetErrorResponse, ErrorResponse],
      example: %{"errors" => %{"version" => ["is already uploaded"]}}
    })
  end

  defmodule ImageFromIndexRequest do
    OpenApiSpex.schema(%{
      title: "ImageFromIndexRequest",
      description: "A container image version, from its index",
      type: :object,
      required: [:vendor, :model, :index],
      properties: %{
        vendor: %Schema{type: :string, description: "The container model's vendor: its registry, such as `docker.io`"},
        model: %Schema{type: :string, description: "The container model: its repository, such as `acme/web`"},
        index: %Schema{
          type: :string,
          description:
            "The image's index, exactly as the registry serves it (`docker buildx imagetools inspect <image> --raw`), as a string of at most 4 MiB"
        },
        reference: %Schema{
          type: :string,
          description:
            "Optional: a tag (kept for the label), a digest (which the index must match) or a whole reference of the model's image"
        },
        label: %Schema{type: :string, description: "Shown in place of the digest. Defaults to the tag in `reference`"},
        notes: %Schema{type: :string}
      },
      example: %{
        "vendor" => "docker.io",
        "model" => "acme/web",
        "index" =>
          ~s({"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae","size":1052,"platform":{"architecture":"arm64","os":"linux"}}]}),
        "reference" => "1.4.0",
        "label" => "1.4.0"
      }
    })
  end

  defmodule ImageFromIndexErrorResponse do
    OpenApiSpex.schema(%{
      description: """
      Not added. Validation failures (a version already added) are keyed by
      field. An index that can't be read, or is for another image, carries a
      single `detail` message instead.
      """,
      type: :object,
      anyOf: [ChangesetErrorResponse, ErrorResponse],
      example: %{
        "errors" => %{
          "detail" => "The index doesn't match the digest in the reference. Send it exactly as the registry serves it."
        }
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
