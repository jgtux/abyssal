defmodule Abyssal.Crypto.TrustedKeysTest do
  use ExUnit.Case, async: false

  alias Abyssal.Crypto.{Identity, TrustedKeys}
  alias Abyssal.Test.IdentityFixture

  @moduletag :tmp_dir

  test "finds a key by its canonical <key_id>.pub filename", %{tmp_dir: tmp} do
    identity = Identity.generate()
    dir = Path.join(tmp, "trusted")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, identity.key_id <> ".pub"), Identity.encode(identity.public))

    IdentityFixture.put_env(:trusted_keys_dir, dir)

    assert {:ok, public} = TrustedKeys.fetch(identity.key_id)
    assert public == identity.public
    assert TrustedKeys.trusted?(identity.key_id)
  end

  # Trusting a publisher is dropping their .pub file into the directory;
  # requiring a particular filename on top of that is a way to be locked out
  # by a copy/paste.
  test "accepts any *.pub whose content hashes to the wanted key id", %{tmp_dir: tmp} do
    identity = Identity.generate()
    dir = Path.join(tmp, "trusted")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "id_ml-dsa-65.pub"), Identity.encode(identity.public))

    IdentityFixture.put_env(:trusted_keys_dir, dir)

    assert {:ok, public} = TrustedKeys.fetch(identity.key_id)
    assert public == identity.public
  end

  test "a key in the directory under the wrong name is still not another key", %{tmp_dir: tmp} do
    a = Identity.generate()
    b = Identity.generate()
    dir = Path.join(tmp, "trusted")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, a.key_id <> ".pub"), Identity.encode(a.public))
    IdentityFixture.put_env(:trusted_keys_dir, dir)

    # b is not trusted just because a trusted file exists.
    assert {:error, :unknown_key} = TrustedKeys.fetch(b.key_id)
  end

  test "a canonical file whose content is a different key is an error, not silently trusted",
       %{tmp_dir: tmp} do
    a = Identity.generate()
    b = Identity.generate()
    dir = Path.join(tmp, "trusted")
    File.mkdir_p!(dir)
    # b's key filed under a's id.
    File.write!(Path.join(dir, a.key_id <> ".pub"), Identity.encode(b.public))
    IdentityFixture.put_env(:trusted_keys_dir, dir)

    assert {:error, {:trusted_key_id_mismatch, _}} = TrustedKeys.fetch(a.key_id)
  end

  test "an absent or empty directory is an unknown key, not a crash", %{tmp_dir: tmp} do
    IdentityFixture.put_env(:trusted_keys_dir, Path.join(tmp, "does-not-exist"))
    assert {:error, :unknown_key} = TrustedKeys.fetch(String.duplicate("0", 64))
  end

  # A key id comes out of a manifest, which is attacker-controlled input and
  # ends up in a filename.
  test "a key id that is not 64 hex characters is refused before touching the filesystem" do
    assert {:error, {:invalid_key_id, "../../etc/passwd"}} =
             TrustedKeys.fetch("../../etc/passwd")

    assert {:error, {:invalid_key_id, _}} = TrustedKeys.fetch(String.duplicate("A", 64))
  end

  test "a .pub holding the wrong number of bytes is an error, not a raised NIF error",
       %{tmp_dir: tmp} do
    dir = Path.join(tmp, "trusted")
    File.mkdir_p!(dir)
    key_id = Identity.key_id(<<>>)
    File.write!(Path.join(dir, key_id <> ".pub"), Base.encode64(:crypto.strong_rand_bytes(100)))
    IdentityFixture.put_env(:trusted_keys_dir, dir)

    assert {:error, {:trusted_key_bad_size, _, 100}} = TrustedKeys.fetch(key_id)
  end
end
