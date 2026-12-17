defmodule Abyssal.Datasets.VerifierTest do
  use ExUnit.Case, async: false

  import Abyssal.Test.IsolatedRoots

  alias Abyssal.Datasets.{Publisher, ReleaseStore, Verifier}

  @moduletag :requires_mkdwarfs

  @source Path.expand("../../../../testdata/hello", __DIR__)

  setup :setup_isolated_roots

  test "a freshly published plaintext dataset passes both checks" do
    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source)

    report = Verifier.verify(manifest)
    assert report == %{sha256: :ok, blocks: :ok}
    assert Verifier.ok?(report)
  end

  test "a bit-flipped plaintext archive fails the digest and the block check" do
    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source)

    archive = ReleaseStore.archive_path("hello", "v1")
    content = File.read!(archive)
    mid = div(byte_size(content), 2)
    <<head::binary-size(mid), byte, tail::binary>> = content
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
    assert report == %{sha256: :ok, blocks: :unverified}
    assert Verifier.ok?(report)
  end

  test "an encrypted archive with the key: the GCM tag is checked, not block hashes" do
    assert {:ok, manifest, km} =
             Publisher.publish("hello", "enc", @source, encrypt: true, recovery: :phrase)

    key = Base.decode16!(km.raw_key_hex, case: :lower)
    assert Verifier.verify(manifest, key) == %{sha256: :ok, blocks: :ok}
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
    assert Verifier.ok?(%{sha256: :ok, blocks: :ok})
    assert Verifier.ok?(%{sha256: :ok, blocks: :unverified})
    refute Verifier.ok?(%{sha256: {:error, :x}, blocks: :ok})
    refute Verifier.ok?(%{sha256: :ok, blocks: {:error, :x}})
  end
end
