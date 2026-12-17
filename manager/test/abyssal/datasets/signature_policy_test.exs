defmodule Abyssal.Datasets.SignaturePolicyTest do
  @moduledoc """
  ABYSSAL_REQUIRE_SIGNATURE: with the policy on, a dataset that cannot be
  attributed is refused at publish, at mount, and at verify. This is the
  control for the downgrade the attack tests document -- without it,
  stripping a signature leaves a valid unsigned manifest.

  Run with: mix test --include requires_mkdwarfs
  """

  use ExUnit.Case, async: false

  import Abyssal.Test.IsolatedRoots

  alias Abyssal.Datasets.{Mounts, Publisher, ReleaseStore, Verifier}
  alias Abyssal.Test.IdentityFixture

  @moduletag :requires_mkdwarfs

  @source Path.expand("../../../../testdata/hello", __DIR__)

  setup :setup_isolated_roots

  defp require_signature!(value), do: IdentityFixture.put_env(:require_signature, value)

  test "publish without --sign is refused under the policy, and creates nothing" do
    require_signature!(true)

    assert {:error, :signature_required} = Publisher.publish("hello", "v1", @source)
    refute File.exists?(ReleaseStore.release_dir("hello", "v1"))
  end

  test "a signed publish still works under the policy" do
    IdentityFixture.install()
    require_signature!(true)

    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source, sign: true)
    assert manifest.signature != nil
  end

  test "an unsigned dataset already in the store cannot be mounted under the policy" do
    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source)
    assert :ok = Mounts.unmount("hello", "v1")

    require_signature!(true)

    assert {:error, :signature_required} = Mounts.ensure_mounted(manifest, nil)
    refute File.exists?(Path.join([Mounts.mount_root(), "hello", "v1", "hello.txt"]))
  end

  test "a signature from a key the manager does not trust does not pass the policy" do
    IdentityFixture.install(trust: false)
    require_signature!(true)

    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source, sign: true)

    # publish's own auto-mount is refused by the same policy (the signer is
    # not in this manager's trusted keys), so there is nothing to unmount.
    _ = Mounts.unmount("hello", "v1")

    assert {:error, :signature_untrusted} = Mounts.ensure_mounted(manifest, nil)
  end

  test "a tampered signed dataset does not pass the policy" do
    IdentityFixture.install()
    require_signature!(true)
    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source, sign: true)
    assert :ok = Mounts.unmount("hello", "v1")

    tampered = %{manifest | compression_profile: "archive"}

    assert {:error, {:bad_signature, :bad_signature}} = Mounts.ensure_mounted(tampered, nil)
  end

  test "verify reports unsigned as :signature_required under the policy, and unsigned without it" do
    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source)

    assert Verifier.verify(manifest).signature == :unsigned
    assert Verifier.ok?(Verifier.verify(manifest))

    require_signature!(true)

    report = Verifier.verify(manifest)
    assert report.signature == {:error, :signature_required}
    refute Verifier.ok?(report)
  end

  test "the policy does not make an ordinary signed+trusted dataset fail" do
    IdentityFixture.install()
    require_signature!(true)
    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source, sign: true)

    report = Verifier.verify(manifest)
    assert report.signature == :ok
    assert Verifier.ok?(report)
  end

  test "with the policy off, a signed dataset is still normal" do
    IdentityFixture.install()
    require_signature!(false)
    assert {:ok, manifest} = Publisher.publish("hello", "v1", @source, sign: true)

    assert Verifier.verify(manifest).signature == :ok
  end
end
