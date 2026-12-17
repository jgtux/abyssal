defmodule Abyssal.Crypto.IdentityTest do
  use ExUnit.Case, async: true

  alias Abyssal.Crypto.Identity

  @moduletag :tmp_dir

  test "generate/0 produces a keypair whose key id is the sha256 of the public key" do
    identity = Identity.generate()

    # FIPS 204 ML-DSA-65 sizes.
    assert byte_size(identity.public) == 1952
    assert byte_size(identity.private) == 4032

    assert identity.key_id ==
             :crypto.hash(:sha256, identity.public) |> Base.encode16(case: :lower)

    assert byte_size(identity.key_id) == 64
  end

  test "sign/verify round-trip, signature is 3309 bytes" do
    %{public: public, private: private} = Identity.generate()
    signature = Identity.sign("manifest bytes", private)

    assert byte_size(signature) == 3309
    assert Identity.verify("manifest bytes", signature, public)
  end

  test "a tampered payload or a different public key fails verification" do
    a = Identity.generate()
    b = Identity.generate()
    signature = Identity.sign("manifest bytes", a.private)

    refute Identity.verify("manifest bytez", signature, a.public)
    refute Identity.verify("manifest bytes", signature, b.public)
  end

  test "signing is hedged: two signatures over the same bytes differ, both verify" do
    %{public: public, private: private} = Identity.generate()
    s1 = Identity.sign("m", private)
    s2 = Identity.sign("m", private)

    refute s1 == s2
    assert Identity.verify("m", s1, public)
    assert Identity.verify("m", s2, public)
  end

  test "encode/decode round-trips raw keys and rejects non-base64" do
    %{public: public, private: private} = Identity.generate()

    assert {:ok, ^public} = Identity.decode(Identity.encode(public))
    assert {:ok, ^private} = Identity.decode(Identity.encode(private))
    assert :error = Identity.decode("not base64!!")
  end

  test "load_private/1 loads the pair, and a mismatched pair is refused", %{tmp_dir: tmp} do
    a = Identity.generate()
    b = Identity.generate()
    path = Path.join(tmp, "id_ml-dsa-65")

    File.write!(path, Identity.encode(a.private))
    File.write!(path <> ".pub", Identity.encode(a.public))

    assert {:ok, loaded} = Identity.load_private(path)
    assert loaded.key_id == a.key_id

    # A private key next to someone else's public key: a real sign/verify
    # probe is the only way to notice (the public key cannot be derived from
    # the private one through :crypto).
    File.write!(path <> ".pub", Identity.encode(b.public))
    assert {:error, :identity_key_pair_mismatch} = Identity.load_private(path)

    assert {:error, {:identity_key_missing, _}} = Identity.load_private(path <> ".nope")
  end

  test "verify/3 answers false for wrong-sized signatures and keys instead of raising" do
    %{public: public, private: private} = Identity.generate()
    signature = Identity.sign("m", private)

    # :crypto raises on a wrong-sized key ("Can't create PKEY fromdata").
    refute Identity.verify("m", <<>>, public)
    refute Identity.verify("m", :crypto.strong_rand_bytes(10), public)
    refute Identity.verify("m", signature, :crypto.strong_rand_bytes(100))
    refute Identity.verify("m", :crypto.strong_rand_bytes(3309), public)
  end

  test "sign/2 refuses a wrong-sized private key loudly" do
    assert_raise ArgumentError, ~r/4032-byte/, fn -> Identity.sign("m", <<1, 2, 3>>) end
  end

  test "load_private/1 rejects a key file of the wrong size", %{tmp_dir: tmp} do
    path = Path.join(tmp, "id_ml-dsa-65")
    File.write!(path, Identity.encode(:crypto.strong_rand_bytes(100)))
    File.write!(path <> ".pub", Identity.encode(:crypto.strong_rand_bytes(1952)))

    assert {:error, {:identity_key_bad_size, ^path, 100, 4032}} = Identity.load_private(path)
  end

  test "load_private/1 warns when the private key is readable by group/others",
       %{tmp_dir: tmp} do
    import ExUnit.CaptureLog

    a = Identity.generate()
    path = Path.join(tmp, "loose_key")
    File.write!(path, Identity.encode(a.private))
    File.write!(path <> ".pub", Identity.encode(a.public))
    File.chmod!(path, 0o644)

    log = capture_log(fn -> assert {:ok, _} = Identity.load_private(path) end)
    assert log =~ "accessible to group/others"
    assert log =~ "600"

    File.chmod!(path, 0o600)
    log = capture_log(fn -> assert {:ok, _} = Identity.load_private(path) end)
    refute log =~ "accessible to group/others"
  end
end
