defmodule Abyssal.Datasets.PublisherTest do
  use ExUnit.Case, async: false

  alias Abyssal.Datasets.{Publisher, ReleaseStore}

  import Abyssal.Test.IsolatedRoots
  import Abyssal.Test.ZfsStub, only: [with_zfs_backend: 3, tmp_mountpoint: 0]

  alias Abyssal.Crypto.Identity
  alias Abyssal.Datasets.Manifest
  alias Abyssal.Test.IdentityFixture

  setup :setup_isolated_roots

  @tag :requires_mkdwarfs
  test "publish builds an archive and a manifest describing the source dir" do
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    assert {:ok, manifest} = Publisher.publish("hello", "v1", source)

    assert manifest.name == "hello"
    assert manifest.version == "v1"
    assert File.exists?(manifest.archive_path)
    assert [%{path: "hello.txt", size: 11}] = manifest.entries
    assert byte_size(manifest.archive_sha256) == 64

    assert {:ok, reloaded} = ReleaseStore.load_manifest("hello", "v1")
    assert reloaded.archive_sha256 == manifest.archive_sha256
  end

  test "publish returns an error for a missing source directory" do
    assert {:error, {:source_dir_not_found, _}} =
             Publisher.publish("nope", "v1", "/does/not/exist")
  end

  @tag :requires_mkdwarfs
  test "encrypted publish returns a 3-tuple, leaves unencrypted publish/3's 2-tuple contract alone" do
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    assert {:ok, plain_manifest} = Publisher.publish("hello", "plain", source)
    assert plain_manifest.encrypted == false

    assert {:ok, enc_manifest, key_material} =
             Publisher.publish("hello", "enc", source, encrypt: true, recovery: :both)

    assert enc_manifest.encrypted == true
    assert enc_manifest.cipher == "aes-256-gcm"
    assert byte_size(Base.decode16!(enc_manifest.nonce, case: :lower)) == 12

    assert byte_size(Base.decode16!(key_material.raw_key_hex, case: :lower)) == 32
    assert key_material.recovery_phrase != nil
    assert length(String.split(key_material.recovery_phrase)) == 24
    assert length(key_material.shares) == 5
    assert key_material.shamir_threshold == 3
    assert key_material.shamir_total == 5

    # archive_sha256 hashes whatever is physically on disk -- proves it's
    # hashing ciphertext, not the plaintext both publishes started from.
    assert plain_manifest.archive_sha256 != enc_manifest.archive_sha256

    # The on-disk file is the wrapped ciphertext, not the plaintext
    # mkdwarfs originally wrote.
    on_disk = File.read!(enc_manifest.archive_path)
    assert binary_part(on_disk, 0, 4) == "ABY1"

    assert {:ok, reloaded} = ReleaseStore.load_manifest("hello", "enc")
    assert reloaded.encrypted == true
    assert reloaded.cipher == "aes-256-gcm"
  end

  @tag :requires_mkdwarfs
  test "encrypted publish requires a valid recovery option" do
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    assert {:error, {:invalid_recovery, nil}} =
             Publisher.publish("hello", "bad-recovery", source, encrypt: true)

    assert {:error, {:invalid_recovery, "nonsense"}} =
             Publisher.publish("hello", "bad-recovery-2", source,
               encrypt: true,
               recovery: "nonsense"
             )
  end

  @tag :requires_mkdwarfs
  test "publish with no explicit profile defers to the dynamic compression policy" do
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()
    expected = Abyssal.Datasets.CompressionPolicy.resolve_dynamic_profile() |> Atom.to_string()

    assert {:ok, manifest} = Publisher.publish("hello", "profile-default", source)
    assert manifest.compression_profile == expected

    assert {:ok, reloaded} = ReleaseStore.load_manifest("hello", "profile-default")
    assert reloaded.compression_profile == expected
  end

  @tag :requires_mkdwarfs
  test "publish accepts each compression profile and records it in the manifest" do
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    for {profile, expected} <- [hot: "hot", balanced: "balanced", archive: "archive"] do
      version = "profile-#{expected}"

      assert {:ok, manifest} =
               Publisher.publish("hello", version, source, compression_profile: profile)

      assert manifest.compression_profile == expected
      assert File.exists?(manifest.archive_path)
    end
  end

  test "publish rejects an invalid compression profile" do
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    assert {:error, {:invalid_compression_profile, "nonsense"}} =
             Publisher.publish("hello", "bad-profile", source, compression_profile: "nonsense")
  end

  # The whole publish flow on the :zfs release backend, with a stub runner
  # standing in for the zfs CLI: the dataset calls are asserted as argv, but
  # everything on disk is real -- mkdwarfs writes into the fake parent's
  # mountpoint, the manifest is written and read back, and the storage
  # fields are recorded. The pool-backed equivalent is zfs_pool_test.exs.
  @tag :requires_mkdwarfs
  test "publish on the :zfs backend creates, sets compression, snapshots, and records both in the manifest" do
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()
    mountpoint = tmp_mountpoint()

    with_zfs_backend("tank/abyssal", &respond(&1, mountpoint), fn ->
      # On a real pool, `zfs create` mounts <mountpoint>/hello/v1 for us.
      # The stub runner creates nothing, so the test makes the directory that
      # mkdwarfs is about to write into -- the archive, manifest and hashes
      # downstream of it are all real.
      File.mkdir_p!(Path.join(mountpoint, "hello/v1"))

      assert {:ok, manifest} =
               Publisher.publish("hello", "v1", source, compression_profile: :archive)

      assert manifest.zfs_dataset == "tank/abyssal/hello/v1"
      assert manifest.zfs_snapshot == "published"
      assert manifest.archive_path == Path.join(mountpoint, "hello/v1/archive.dwarfs")
      assert File.exists?(manifest.archive_path)

      assert {:ok, reloaded} = ReleaseStore.load_manifest("hello", "v1")
      assert reloaded.zfs_dataset == "tank/abyssal/hello/v1"
      assert reloaded.zfs_snapshot == "published"

      # archive -> compression=off; see ReleaseStore.zfs_compression/1.
      assert_receive {:zfs_call, ["set", "compression=off", "tank/abyssal/hello/v1"]}

      # The snapshot has to come after the manifest is on disk, or the
      # snapshot wouldn't contain the manifest that describes it.
      assert_receive {:zfs_call, ["snapshot", "tank/abyssal/hello/v1@published"]}
    end)
  end

  @tag :requires_mkdwarfs
  test "a failed mkdwarfs on the :zfs backend destroys the dataset instead of leaving a name squat" do
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    # mkdwarfs is given a release directory under a mountpoint that does not
    # exist, so it fails to write the archive -- deterministically, and as
    # any user (a chmod-based failure would be undone by root, and CI and a
    # dev box don't necessarily run as the same user). The dataset
    # prepare_release/3 already created must not survive: the retry after
    # fixing whatever broke would otherwise be refused as :already_published.
    missing_mountpoint =
      Path.join(System.tmp_dir!(), "abyssal_no_such_mount_#{System.unique_integer([:positive])}")

    with_zfs_backend("tank/abyssal", &respond(&1, missing_mountpoint), fn ->
      assert {:error, {:mkdwarfs_failed, _, _}} =
               Publisher.publish("hello", "v1", source, compression_profile: :balanced)

      assert_receive {:zfs_call, ["destroy", "-r", "tank/abyssal/hello/v1"]}
    end)
  end

  # Canned answers for the fake parent's mountpoint; everything else (create,
  # set, snapshot, destroy) succeeds, and the `list` existence probe answers
  # "does not exist" so a publish proceeds.
  defp respond(["get", "-H", "-o", "value", "mountpoint", "tank/abyssal"], mountpoint),
    do: {mountpoint <> "\n", 0}

  defp respond(["list" | _], _mountpoint), do: {"", 1}
  defp respond(_argv, _mountpoint), do: {"", 0}

  @tag :requires_mkdwarfs
  test "publish with sign: true signs the manifest with the configured identity" do
    identity = IdentityFixture.install()
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    assert {:ok, manifest} = Publisher.publish("hello", "v1", source, sign: true)

    assert manifest.signature_alg == "ml-dsa-65"
    assert manifest.signer_key_id == identity.key_id

    assert {:ok, signature} = Identity.decode(manifest.signature)
    assert byte_size(signature) == 3309

    # The signature covers the canonical manifest payload, so it checks out
    # against the publisher's public key.
    payload = Manifest.canonical_payload(manifest)
    assert Identity.verify(payload, signature, identity.public)

    # And it survives the JSON round trip: verify sees the same bytes.
    assert {:ok, reloaded} = ReleaseStore.load_manifest("hello", "v1")
    assert reloaded.signature == manifest.signature
    assert reloaded.signer_key_id == identity.key_id
    assert Identity.verify(Manifest.canonical_payload(reloaded), signature, identity.public)
  end

  @tag :requires_mkdwarfs
  test "publish with sign: true and no identity key fails before touching the release store" do
    IdentityFixture.put_env(:identity_key_path, nil)
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    assert {:error, :signing_key_not_configured} =
             Publisher.publish("hello", "v1", source, sign: true)

    # Signing is resolved before prepare_release/3, so nothing was created
    # and a later retry after configuring a key is not blocked.
    refute File.exists?(ReleaseStore.release_dir("hello", "v1"))
  end

  @tag :requires_mkdwarfs
  test "an unsigned publish leaves the signature fields nil" do
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    assert {:ok, manifest} = Publisher.publish("hello", "v1", source)
    assert manifest.signature == nil
    assert manifest.signer_key_id == nil
    assert manifest.signature_alg == nil
  end

  @tag :requires_mkdwarfs
  test "publish with sign: true unlocks a passphrase-encrypted identity key" do
    identity = IdentityFixture.install(passphrase: "correct horse")
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    assert {:ok, manifest} = Publisher.publish("hello", "v1", source, sign: true)

    assert manifest.signer_key_id == identity.key_id
    assert {:ok, sig} = Identity.decode(manifest.signature)
    assert Identity.verify(Manifest.canonical_payload(manifest), sig, identity.public)
  end

  @tag :requires_mkdwarfs
  test "publish with sign: true and a locked identity key says so instead of signing nothing" do
    IdentityFixture.install(passphrase: "correct horse")
    # The key file is encrypted and the manager has no passphrase configured.
    IdentityFixture.put_env(:identity_passphrase_file, nil)
    IdentityFixture.put_env(:identity_passphrase, nil)
    source = Path.join(__DIR__, "../../../../testdata/hello") |> Path.expand()

    assert {:error, :identity_key_locked} = Publisher.publish("hello", "v1", source, sign: true)
    refute File.exists?(ReleaseStore.release_dir("hello", "v1"))
  end
end
