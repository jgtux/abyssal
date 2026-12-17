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

  describe "passphrase-encrypted key files" do
    test "encrypt/decrypt round-trip; the file is JSON carrying its own KDF parameters" do
      %{private: private} = Identity.generate()

      assert {:ok, json} = Identity.encrypt_private(private, "correct horse", iterations: 1_000)
      decoded = Jason.decode!(json)

      assert decoded["format"] == "abyssal-identity-enc-v1"
      assert decoded["kdf"] == "pbkdf2-hmac-sha256"
      assert decoded["cipher"] == "aes-256-gcm"
      assert decoded["iterations"] == 1_000

      assert Identity.encrypted_key_file?(json)
      assert {:ok, ^private} = Identity.decrypt_private(json, "correct horse")
    end

    test "the default KDF cost is 600k PBKDF2-HMAC-SHA256 iterations" do
      # Recorded in every file so raising this later cannot lock anyone out of
      # keys written under the old default.
      assert Identity.kdf_iterations() == 600_000
    end

    test "a wrong passphrase and a tampered ciphertext are both :bad_passphrase" do
      %{private: private} = Identity.generate()
      {:ok, json} = Identity.encrypt_private(private, "right", iterations: 1_000)

      assert {:error, :bad_passphrase} = Identity.decrypt_private(json, "wrong")

      tampered =
        json
        |> Jason.decode!()
        |> Map.update!("ciphertext", fn encoded ->
          <<byte, rest::binary>> = Base.decode64!(encoded)
          Base.encode64(<<Bitwise.bxor(byte, 1), rest::binary>>)
        end)
        |> Jason.encode!()

      assert {:error, :bad_passphrase} = Identity.decrypt_private(tampered, "right")
    end

    test "a structurally broken envelope is :identity_key_corrupt, not a crash" do
      assert {:error, :identity_key_corrupt} = Identity.decrypt_private("{}", "x")

      assert {:error, :identity_key_corrupt} =
               Identity.decrypt_private(~s({"format":"nope"}), "x")

      assert {:error, :identity_key_corrupt} = Identity.decrypt_private("not json", "x")
    end

    test "an empty passphrase is refused rather than writing a key encrypted with nothing" do
      %{private: private} = Identity.generate()
      assert {:error, :empty_passphrase} = Identity.encrypt_private(private, "")
    end

    test "write_private with no passphrase keeps the plaintext form, mode 0600",
         %{tmp_dir: tmp} do
      %{private: private} = Identity.generate()
      path = Path.join(tmp, "id_plain")

      assert :ok = Identity.write_private(path, private)

      assert File.read!(path) == Identity.encode(private)
      refute Identity.encrypted_key_file?(File.read!(path))
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    end

    test "load_private: locked without a passphrase, unlocks with one, rejects a wrong one",
         %{tmp_dir: tmp} do
      a = Identity.generate()
      path = Path.join(tmp, "id_enc")
      assert :ok = Identity.write_private(path, a.private, "sekrit", iterations: 1_000)
      File.write!(path <> ".pub", Identity.encode(a.public))

      assert {:error, :identity_key_locked} = Identity.load_private(path)

      put_env(:identity_passphrase, "sekrit")
      assert {:ok, loaded} = Identity.load_private(path)
      assert loaded.key_id == a.key_id

      put_env(:identity_passphrase, "wrong")
      assert {:error, :bad_passphrase} = Identity.load_private(path)
    end

    test "load_private reads the passphrase from a file (the form to prefer over the env var)",
         %{tmp_dir: tmp} do
      a = Identity.generate()
      path = Path.join(tmp, "id_enc")
      assert :ok = Identity.write_private(path, a.private, "from-file", iterations: 1_000)
      File.write!(path <> ".pub", Identity.encode(a.public))

      passphrase_path = Path.join(tmp, "pass")
      File.write!(passphrase_path, "from-file\n")
      put_env(:identity_passphrase_file, passphrase_path)

      assert {:ok, loaded} = Identity.load_private(path)
      assert loaded.key_id == a.key_id
    end
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:abyssal, key)
    Application.put_env(:abyssal, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:abyssal, key, old)
        :error -> Application.delete_env(:abyssal, key)
      end
    end)
  end
end
