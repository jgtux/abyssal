defmodule Abyssal.Datasets.VerifierTest do
  use ExUnit.Case, async: false

  import Abyssal.Test.IsolatedRoots

  alias Abyssal.Datasets.{Publisher, ReleaseStore, Verifier}
  alias Abyssal.Test.IdentityFixture

  @moduletag :requires_mkdwarfs

  @source Path.expand("../../../../testdata/hello", __DIR__)

  setup :setup_isolated_roots

  test "a freshly published plaintext dataset passes both checks" do
    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source)

    report = Verifier.verify(manifest)
    assert report == %{sha256: :ok, blocks: :ok, signature: :unsigned}
    assert Verifier.ok?(report)
  end

  test "a bit-flipped plaintext archive fails the digest and the block check" do
    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source)

    archive = ReleaseStore.archive_path("hello", "v1")
    content = File.read!(archive)
    mid = div(byte_size(content), 2)
    <<head::binary-size(^mid), byte, tail::binary>> = content
    File.write!(archive, <<head::binary, Bitwise.bxor(byte, 1), tail::binary>>)

    report = Verifier.verify(manifest)

    assert {:error, {:sha256_mismatch, expected, _actual}} = report.sha256
    assert expected == manifest.archive_sha256

    # dwarfsck's own per-block checks catch it too -- this is the check the
    # whole-file digest cannot do: it names the failing section.
    assert {:error, _} = report.blocks
    refute Verifier.ok?(report)
  end

  test "an encrypted archive without key material: digest ok, blocks unverified" do
    assert {:ok, manifest, _km} =
             Publisher.publish("hello", "enc", @source, encrypt: true, recovery: :phrase)

    report = Verifier.verify(manifest)

    # Not a failure: the digest matched, and the block check *cannot* run on
    # ciphertext. Verifier.ok?/1 says so out loud instead of implying a pass.
    assert report == %{sha256: :ok, blocks: :unverified, signature: :unsigned}
    assert Verifier.ok?(report)
  end

  test "an encrypted archive with the key: the GCM tag is checked, not block hashes" do
    assert {:ok, manifest, km} =
             Publisher.publish("hello", "enc", @source, encrypt: true, recovery: :phrase)

    key = Base.decode16!(km.raw_key_hex, case: :lower)
    assert Verifier.verify(manifest, key) == %{sha256: :ok, blocks: :ok, signature: :unsigned}
  end

  test "an encrypted archive with the wrong key fails the block check but not the digest" do
    assert {:ok, manifest, _km} =
             Publisher.publish("hello", "enc", @source, encrypt: true, recovery: :phrase)

    report = Verifier.verify(manifest, :crypto.strong_rand_bytes(32))

    assert report.sha256 == :ok
    assert {:error, :decrypt_failed} = report.blocks
    refute Verifier.ok?(report)
  end

  test "sha256_file/1 streams a file and reports a missing one as posix" do
    path = Path.join(System.tmp_dir!(), "verifier_#{System.unique_integer([:positive])}.bin")
    File.write!(path, "hello world")
    on_exit(fn -> File.rm(path) end)

    assert {:ok, hex} = Verifier.sha256_file(path)

    assert hex ==
             :crypto.hash(:sha256, "hello world") |> Base.encode16(case: :lower)

    assert {:error, :enoent} = Verifier.sha256_file(path <> ".missing")
  end

  test "ok?/1 counts an unrun block check as not-a-failure and either error as one" do
    assert Verifier.ok?(%{sha256: :ok, blocks: :ok, signature: :unsigned})
    assert Verifier.ok?(%{sha256: :ok, blocks: :unverified, signature: :ok})
    refute Verifier.ok?(%{sha256: {:error, :x}, blocks: :ok, signature: :ok})
    refute Verifier.ok?(%{sha256: :ok, blocks: {:error, :x}, signature: :ok})
    refute Verifier.ok?(%{sha256: :ok, blocks: :ok, signature: :untrusted})
    refute Verifier.ok?(%{sha256: :ok, blocks: :ok, signature: {:error, :bad_signature}})
  end

  describe "signature" do
    test "an unsigned dataset reports :unsigned and is still ok?/1" do
      assert {:ok, manifest} = Publisher.publish("hello", "v1", @source)

      report = Verifier.verify(manifest)
      assert report.signature == :unsigned
      assert Verifier.ok?(report)
    end

    test "a signed manifest verified against a trusted key is :ok" do
      IdentityFixture.install()
      assert {:ok, manifest} = Publisher.publish("hello", "v1", @source, sign: true)

      assert Verifier.verify(manifest).signature == :ok
    end

    test "a signed manifest whose claim was edited afterwards is :bad_signature" do
      IdentityFixture.install()
      assert {:ok, manifest} = Publisher.publish("hello", "v1", @source, sign: true)

      # The archive is untouched, so the digest still matches -- only the
      # signature sees that the manifest now claims something else.
      tampered = Map.put(manifest, :compression_profile, "archive")
      report = Verifier.verify(tampered)

      assert report.sha256 == :ok
      assert report.signature == {:error, :bad_signature}
      refute Verifier.ok?(report)
    end

    test "a signed manifest from a key the verifier does not trust is :untrusted" do
      IdentityFixture.install(trust: false)
      assert {:ok, manifest} = Publisher.publish("hello", "v1", @source, sign: true)

      report = Verifier.verify(manifest)

      # Not a failed signature: it may well be valid, for a key nobody here
      # was told to trust. Not authenticity either.
      assert report.signature == :untrusted
      refute Verifier.ok?(report)
    end

    test "an unknown algorithm is refused rather than assumed" do
      IdentityFixture.install()
      assert {:ok, manifest} = Publisher.publish("hello", "v1", @source, sign: true)

      report = Verifier.verify(Map.put(manifest, :signature_alg, "rsa-2048"))

      assert report.signature == {:error, {:unsupported_signature_algorithm, "rsa-2048"}}
    end

    test "a garbage signature is reported, not crashed on" do
      IdentityFixture.install()
      assert {:ok, manifest} = Publisher.publish("hello", "v1", @source, sign: true)

      report = Verifier.verify(Map.put(manifest, :signature, "!!!not base64!!!"))

      assert report.signature == {:error, :malformed_signature}
    end
  end
end
