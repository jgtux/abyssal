defmodule Abyssal.V1.PublishDatasetRequest do
  @moduledoc false

  use Protobuf,
    full_name: "abyssal.v1.PublishDatasetRequest",
    protoc_gen_elixir_version: "0.17.0",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:version, 2, type: :string)
  field(:source_dir, 3, type: :string, json_name: "sourceDir")
  field(:encrypt, 4, type: :bool)
  field(:recovery, 5, type: :string)
  field(:shamir_threshold, 6, type: :uint32, json_name: "shamirThreshold")
  field(:shamir_shares, 7, type: :uint32, json_name: "shamirShares")
  field(:compression_profile, 8, type: :string, json_name: "compressionProfile")
  field(:sign, 9, type: :bool)
end

defmodule Abyssal.V1.PublishDatasetResponse do
  @moduledoc false

  use Protobuf,
    full_name: "abyssal.v1.PublishDatasetResponse",
    protoc_gen_elixir_version: "0.17.0",
    syntax: :proto3

  field(:archive_path, 1, type: :string, json_name: "archivePath")
  field(:archive_sha256, 2, type: :string, json_name: "archiveSha256")
  field(:entry_count, 3, type: :uint32, json_name: "entryCount")
  field(:created_at, 4, type: :int64, json_name: "createdAt")
  field(:encrypted, 5, type: :bool)
  field(:raw_key_hex, 6, type: :string, json_name: "rawKeyHex")
  field(:recovery_phrase, 7, type: :string, json_name: "recoveryPhrase")
  field(:shares, 8, repeated: true, type: :string)
  field(:shamir_threshold, 9, type: :uint32, json_name: "shamirThreshold")
  field(:shamir_total, 10, type: :uint32, json_name: "shamirTotal")
  field(:compression_profile, 11, type: :string, json_name: "compressionProfile")
  field(:signer_key_id, 12, type: :string, json_name: "signerKeyId")
end

defmodule Abyssal.V1.ReadRangeRequest do
  @moduledoc false

  use Protobuf,
    full_name: "abyssal.v1.ReadRangeRequest",
    protoc_gen_elixir_version: "0.17.0",
    syntax: :proto3

  oneof(:key_material, 0)

  field(:name, 1, type: :string)
  field(:version, 2, type: :string)
  field(:entry_path, 3, type: :string, json_name: "entryPath")
  field(:offset, 4, type: :uint64)
  field(:length, 5, type: :uint64)
  field(:raw_key_hex, 6, type: :string, json_name: "rawKeyHex", oneof: 0)
  field(:recovery_phrase, 7, type: :string, json_name: "recoveryPhrase", oneof: 0)
  field(:shares, 8, type: Abyssal.V1.KeyShares, oneof: 0)
end

defmodule Abyssal.V1.KeyShares do
  @moduledoc false

  use Protobuf,
    full_name: "abyssal.v1.KeyShares",
    protoc_gen_elixir_version: "0.17.0",
    syntax: :proto3

  field(:share, 1, repeated: true, type: :string)
end

defmodule Abyssal.V1.ReadRangeResponse do
  @moduledoc false

  use Protobuf,
    full_name: "abyssal.v1.ReadRangeResponse",
    protoc_gen_elixir_version: "0.17.0",
    syntax: :proto3

  field(:data, 1, type: :bytes)
  field(:bytes_read, 2, type: :uint64, json_name: "bytesRead")
  field(:eof, 3, type: :bool)
end

defmodule Abyssal.V1.MountDatasetRequest do
  @moduledoc false

  use Protobuf,
    full_name: "abyssal.v1.MountDatasetRequest",
    protoc_gen_elixir_version: "0.17.0",
    syntax: :proto3

  oneof(:key_material, 0)

  field(:name, 1, type: :string)
  field(:version, 2, type: :string)
  field(:raw_key_hex, 3, type: :string, json_name: "rawKeyHex", oneof: 0)
  field(:recovery_phrase, 4, type: :string, json_name: "recoveryPhrase", oneof: 0)
  field(:shares, 5, type: Abyssal.V1.KeyShares, oneof: 0)
end

defmodule Abyssal.V1.MountDatasetResponse do
  @moduledoc false

  use Protobuf,
    full_name: "abyssal.v1.MountDatasetResponse",
    protoc_gen_elixir_version: "0.17.0",
    syntax: :proto3

  field(:mountpoint, 1, type: :string)
  field(:encrypted, 2, type: :bool)
end

defmodule Abyssal.V1.UnmountDatasetRequest do
  @moduledoc false

  use Protobuf,
    full_name: "abyssal.v1.UnmountDatasetRequest",
    protoc_gen_elixir_version: "0.17.0",
    syntax: :proto3

  field(:name, 1, type: :string)
  field(:version, 2, type: :string)
end

defmodule Abyssal.V1.UnmountDatasetResponse do
  @moduledoc false

  use Protobuf,
    full_name: "abyssal.v1.UnmountDatasetResponse",
    protoc_gen_elixir_version: "0.17.0",
    syntax: :proto3
end

defmodule Abyssal.V1.VerifyDatasetRequest do
  @moduledoc false

  use Protobuf,
    full_name: "abyssal.v1.VerifyDatasetRequest",
    protoc_gen_elixir_version: "0.17.0",
    syntax: :proto3

  oneof(:key_material, 0)

  field(:name, 1, type: :string)
  field(:version, 2, type: :string)
  field(:raw_key_hex, 3, type: :string, json_name: "rawKeyHex", oneof: 0)
  field(:recovery_phrase, 4, type: :string, json_name: "recoveryPhrase", oneof: 0)
  field(:shares, 5, type: Abyssal.V1.KeyShares, oneof: 0)
end

defmodule Abyssal.V1.VerifyDatasetResponse do
  @moduledoc false

  use Protobuf,
    full_name: "abyssal.v1.VerifyDatasetResponse",
    protoc_gen_elixir_version: "0.17.0",
    syntax: :proto3

  field(:sha256_ok, 1, type: :bool, json_name: "sha256Ok")
  field(:blocks, 2, type: :string)
  field(:detail, 3, type: :string)
  field(:signature, 4, type: :string)
  field(:signer_key_id, 5, type: :string, json_name: "signerKeyId")
end

defmodule Abyssal.V1.AbyssalManager.Service do
  @moduledoc false

  use GRPC.Service, name: "abyssal.v1.AbyssalManager", protoc_gen_elixir_version: "0.17.0"

  rpc(:PublishDataset, Abyssal.V1.PublishDatasetRequest, Abyssal.V1.PublishDatasetResponse)

  rpc(:ReadRange, Abyssal.V1.ReadRangeRequest, Abyssal.V1.ReadRangeResponse)

  rpc(:MountDataset, Abyssal.V1.MountDatasetRequest, Abyssal.V1.MountDatasetResponse)

  rpc(:UnmountDataset, Abyssal.V1.UnmountDatasetRequest, Abyssal.V1.UnmountDatasetResponse)

  rpc(:VerifyDataset, Abyssal.V1.VerifyDatasetRequest, Abyssal.V1.VerifyDatasetResponse)
end

defmodule Abyssal.V1.AbyssalManager.Stub do
  @moduledoc false

  use GRPC.Stub, service: Abyssal.V1.AbyssalManager.Service
end
