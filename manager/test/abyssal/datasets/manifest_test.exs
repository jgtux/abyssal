defmodule Abyssal.Datasets.ManifestTest do
  use ExUnit.Case, async: true

  alias Abyssal.Datasets.Manifest

  defp sample(overrides \\ %{}) do
    Map.merge(
      %Manifest{
        name: "hello",
        version: "v1",
        created_at: ~U[2026-12-17 12:00:00Z],
        archive_path: "/srv/abyssal/hello/v1/archive.dwarfs",
        archive_sha256: String.duplicate("a", 64),
        entries: [%{path: "hello.txt", size: 11}],
        compression_profile: "balanced"
      },
      overrides
    )
  end

  test "round-trips through JSON with the ZFS storage fields" do
    manifest =
      sample(%{
        zfs_dataset: "tank/abyssal/hello/v1",
        zfs_snapshot: "published",
        encrypted: true,
        cipher: "aes-256-gcm",
        nonce: String.duplicate("0", 24)
      })

    assert {:ok, reloaded} = manifest |> Manifest.to_json() |> Manifest.from_json()

    assert reloaded.zfs_dataset == "tank/abyssal/hello/v1"
    assert reloaded.zfs_snapshot == "published"
    assert reloaded.encrypted
    assert reloaded.cipher == "aes-256-gcm"
    assert reloaded.created_at == manifest.created_at
    assert reloaded.entries == manifest.entries
  end

  test "a plain :dir publish records no ZFS fields" do
    assert {:ok, reloaded} = sample() |> Manifest.to_json() |> Manifest.from_json()
    assert reloaded.zfs_dataset == nil
    assert reloaded.zfs_snapshot == nil
  end

  # Manifests written by older builds have neither the crypto nor the ZFS
  # keys. They sit in the release store forever (artifacts are immutable), so
  # loading one has to keep working -- the Map.get defaults in from_json/1 are
  # load-bearing, not decoration.
  test "a manifest from before those fields existed still loads" do
    legacy = ~s({
      "name": "hello",
      "version": "v0",
      "created_at": "2026-07-17T10:00:00Z",
      "archive_path": "/data/releases/hello/v0/archive.dwarfs",
      "archive_sha256": "#{String.duplicate("b", 64)}",
      "entries": [{"path": "hello.txt", "size": 11}]
    })

    assert {:ok, reloaded} = Manifest.from_json(legacy)
    assert reloaded.encrypted == false
    assert reloaded.cipher == nil
    assert reloaded.compression_profile == "balanced"
    assert reloaded.zfs_dataset == nil
    assert reloaded.zfs_snapshot == nil
  end

  test "a truncated or malformed manifest is an error, not a crash" do
    assert {:error, _} = Manifest.from_json("{\"name\": \"hello\"")
    assert {:error, _} = Manifest.from_json(~s({"name": "hello"}))
  end
end
