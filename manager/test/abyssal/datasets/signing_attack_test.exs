defmodule Abyssal.Datasets.SigningAttackTest do
  @moduledoc """
  Signed-manifest authenticity against an attacker who can write the release
  store: each case is a concrete forgery attempt and the property that stops
  it. Complements verifier_test (the happy paths).

  Run with: mix test --include requires_mkdwarfs
  """

  use ExUnit.Case, async: false

  import Abyssal.Test.IsolatedRoots

  alias Abyssal.Crypto.{Identity, TrustedKeys}
  alias Abyssal.Datasets.{Manifest, Publisher, ReleaseStore, Verifier}
  alias Abyssal.Test.IdentityFixture

  @moduletag :requires_mkdwarfs

  @source Path.expand("../../../../testdata/hello", __DIR__)

  setup :setup_isolated_roots

  defp publish_signed!(version \\ "v1") do
    IdentityFixture.install()
    assert {:ok, manifest} = Publisher.publish("hello", version, @source, sign: true)
    manifest
  end

  test "stripping the signature downgrades a signed dataset to unsigned -- the documented limit" do
    manifest = publish_signed!()

    stripped = %{
      manifest
      | signature_alg: nil,
        signer_key_id: nil,
        signature: nil
    }

    report = Verifier.verify(stripped)

    # Nothing here proves the dataset was signed: the signature was removed
    # and what is left is a valid unsigned manifest. This is why
    # `verify --require-signature` exists -- and why "no signature" must never
    # be read as "was never signed".
    assert report.signature == :unsigned
    assert Verifier.ok?(report)
  end

  test "relabelling the signer to a trusted key id does not make a forgery verify" do
    trusted = IdentityFixture.install()
    attacker = Identity.generate()

    # Attacker signs the manifest with their own key, but claims the trusted
    # publisher's key id so a verifier looks up the trusted public key.
    manifest =
      %Manifest{
        name: "hello",
        version: "v1",
        created_at: ~U[2026-12-17 12:00:00Z],
        archive_path: "/x/archive.dwarfs",
        archive_sha256: String.duplicate("a", 64),
        entries: [%{path: "hello.txt", size: 11}]
      }

    payload = Manifest.canonical_payload(manifest)

    forged = %Manifest{
      manifest
      | signature_alg: Identity.algorithm_name(),
        signer_key_id: trusted.key_id,
        signature: Identity.encode(Identity.sign(payload, attacker.private))
    }

    assert Verifier.verify(forged).signature == {:error, :bad_signature}
  end

  test "a signature cannot be transplanted onto another dataset" do
    identity = IdentityFixture.install()
    assert {:ok, other} = Publisher.publish("hello", "v2", @source, sign: true)

    # `other` is genuinely signed by the trusted identity, but for v2; reuse
    # its signature bytes on a v1 manifest.
    forged_v1 =
      %Manifest{
        name: "hello",
        version: "v1",
        created_at: other.created_at,
        archive_path: other.archive_path,
        archive_sha256: other.archive_sha256,
        entries: other.entries,
        signature_alg: other.signature_alg,
        signer_key_id: identity.key_id,
        signature: other.signature
      }

    assert Verifier.verify(forged_v1).signature == {:error, :bad_signature}
  end

  test "every signed field is bound by the signature" do
    manifest = publish_signed!()
    base = Manifest.canonical_payload(manifest)

    for {field, value} <- [
          archive_sha256: String.duplicate("f", 64),
          entries: [%{path: "evil.txt", size: 4}],
          compression_profile: "archive",
          encrypted: true,
          zfs_dataset: "tank/abyssal/hello/v1",
          version: "v2"
        ] do
      tampered = Map.put(manifest, field, value)
      assert Manifest.canonical_payload(tampered) != base
      assert Verifier.verify(tampered).signature == {:error, :bad_signature}
    end
  end

  test "a swapped archive is caught by the digest the signature covers" do
    manifest = publish_signed!()
    assert {:ok, _} = Publisher.publish("hello", "v1-other", @source)

    # The manifest and its signature are untouched; only the artifact on disk
    # changed -- signature still ok, digest is what fails.
    File.write!(
      ReleaseStore.archive_path("hello", "v1"),
      File.read!(ReleaseStore.archive_path("hello", "v1-other"))
    )

    report = Verifier.verify(manifest)

    assert report.signature == :ok
    assert {:error, {:sha256_mismatch, _, _}} = report.sha256
    refute Verifier.ok?(report)
  end

  test "a signed manifest replayed into another version's directory is refused at load" do
    publish_signed!()

    replayed = File.read!(ReleaseStore.manifest_path("hello", "v1"))
    File.mkdir_p!(ReleaseStore.release_dir("hello", "v2"))
    File.write!(ReleaseStore.manifest_path("hello", "v2"), replayed)

    # Otherwise verify/read-range would follow manifest.name/version to v1's
    # archive and report a perfectly valid dataset for a v2 request.
    assert {:error, {:manifest_mismatch, {"hello", "v2"}, {"hello", "v1"}}} =
             ReleaseStore.load_manifest("hello", "v2")
  end

  test "unknown JSON keys are ignored, known fields are covered by the signature" do
    manifest = publish_signed!()
    path = ReleaseStore.manifest_path("hello", "v1")
    original = File.read!(path)
    decoded = Jason.decode!(original)

    # A key the struct has no field for: from_json drops it and
    # canonical_payload is built from the struct, so it never becomes part
    # of what is verified -- it is inert, not trusted.
    with_extra =
      decoded
      |> Map.put("attacker_extra", "whatever")
      |> Jason.encode!(pretty: true)

    File.write!(path, with_extra)
    assert {:ok, reloaded} = ReleaseStore.load_manifest("hello", "v1")
    assert Verifier.verify(reloaded).signature == :ok

    # A field the struct *does* have is not inert: injecting one changes the
    # manifest and the signature no longer matches.
    with_known =
      decoded
      |> Map.put("zfs_snapshot", "not-really")
      |> Jason.encode!(pretty: true)

    File.write!(path, with_known)
    assert {:ok, injected} = ReleaseStore.load_manifest("hello", "v1")
    assert Verifier.verify(injected).signature == {:error, :bad_signature}

    File.write!(path, original)
    assert {:ok, restored} = ReleaseStore.load_manifest("hello", "v1")
    assert Verifier.verify(restored).signature == :ok
  end

  test "a signature with a missing algorithm is refused, not guessed at" do
    manifest = publish_signed!()
    tampered = %{manifest | signature_alg: nil}

    assert Verifier.verify(tampered).signature ==
             {:error, {:unsupported_signature_algorithm, nil}}
  end

  test "malformed signatures answer false instead of raising" do
    manifest = publish_signed!()

    for garbage <- [
          "",
          "AAAA",
          Base.encode64(:crypto.strong_rand_bytes(10)),
          Base.encode64(:crypto.strong_rand_bytes(3309))
        ] do
      report = Verifier.verify(%{manifest | signature: garbage})

      assert {:error, :bad_signature} = report.signature
      refute Verifier.ok?(report)
    end
  end

  test "a corrupt file in the trusted keys directory is an error, not a crash" do
    dir = Path.join(System.tmp_dir!(), "trusted_corrupt_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    key_id = Identity.key_id(<<>>)
    # Right name, wrong-sized content: :crypto would raise on this key.
    File.write!(Path.join(dir, key_id <> ".pub"), Base.encode64(:crypto.strong_rand_bytes(100)))
    IdentityFixture.put_env(:trusted_keys_dir, dir)

    assert {:error, {:trusted_key_bad_size, _, 100}} = TrustedKeys.fetch(key_id)
  end
end
