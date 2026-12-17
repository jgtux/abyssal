defmodule Abyssal.Crypto.Identity do
  @moduledoc """
  ML-DSA-65 signing identities (NIST FIPS 204) using OTP's own `:crypto` --
  OTP 29 ships `mldsa65` next to `mlkem768`, so there is no dependency and
  no external binary to pin.

  An identity is a 4032-byte expanded private key and a 1952-byte public key.
  The *key id* is the sha256 of the public key, hex encoded: that is what a
  manifest records and what a verifier looks up, so "trusting a publisher"
  means knowing this id (or their `.pub` file) out of band.

  On-disk form is base64 text, one key per file (private: mode 0600):

      abyssal keygen --identity-key ~/.abyssal/id_ml-dsa-65
      # writes ~/.abyssal/id_ml-dsa-65 (private) and .pub (public)

  Signing is hedged (ML-DSA signs with fresh randomness), so two signatures
  over the same bytes differ -- only verification matters, never equality
  of signature bytes.
  """

  alias Abyssal.Crypto.AesGcm

  require Logger

  @alg :mldsa65
  @algorithm_name "ml-dsa-65"

  # FIPS 204 ML-DSA-65 sizes. Checked before handing anything to :crypto:
  # NIF calls raise on a wrong-sized key ("Can't create PKEY fromdata") or
  # signature rather than returning false, and key material is exactly the
  # kind of input that arrives from a file or another process.
  @public_key_bytes 1952
  @private_key_bytes 4032
  @signature_bytes 3309

  @type private_key :: binary()
  @type public_key :: binary()

  @doc "Expected byte length of an ML-DSA-65 public key."
  def public_key_bytes, do: @public_key_bytes
  @doc "Expected byte length of an ML-DSA-65 (expanded) private key."
  def private_key_bytes, do: @private_key_bytes
  @doc "Expected byte length of an ML-DSA-65 signature."
  def signature_bytes, do: @signature_bytes

  @doc "The algorithm name recorded in a manifest."
  @spec algorithm_name() :: String.t()
  def algorithm_name, do: @algorithm_name

  @doc "Generates a fresh ML-DSA-65 identity."
  @spec generate() :: %{public: public_key(), private: private_key(), key_id: String.t()}
  def generate do
    {public, private} = :crypto.generate_key(@alg, [])
    %{public: public, private: private, key_id: key_id(public)}
  end

  @doc "sha256 of the public key, lowercase hex. What a manifest records as signer_key_id."
  @spec key_id(public_key()) :: String.t()
  def key_id(public) when is_binary(public) do
    :crypto.hash(:sha256, public) |> Base.encode16(case: :lower)
  end

  @spec sign(binary(), private_key()) :: binary()
  def sign(data, private) when is_binary(data) and is_binary(private) do
    if byte_size(private) != @private_key_bytes do
      raise ArgumentError, "expected a #{@private_key_bytes}-byte ML-DSA-65 private key"
    end

    :crypto.sign(@alg, :none, data, private)
  end

  @doc """
  Verifies `signature` over `data` with `public`.

  Answers false -- never raises -- for a signature or public key of the
  wrong size: a caller checking an untrusted manifest should get "not
  verified", not a crash.
  """
  @spec verify(binary(), binary(), public_key()) :: boolean()
  def verify(data, signature, public)
      when is_binary(data) and is_binary(signature) and is_binary(public) do
    if byte_size(signature) == @signature_bytes and byte_size(public) == @public_key_bytes do
      :crypto.verify(@alg, :none, data, signature, public)
    else
      false
    end
  end

  def verify(_data, _signature, _public), do: false

  @doc "Base64 of a raw key or signature -- the encoding used in files and manifests."
  def encode(binary) when is_binary(binary), do: Base.encode64(binary)

  @spec decode(String.t()) :: {:ok, binary()} | :error
  def decode(text) when is_binary(text), do: Base.decode64(String.trim(text))

  # --- passphrase protection ---------------------------------------------

  # Encrypted key files are JSON so the KDF parameters travel with the
  # ciphertext; a plaintext key file is just base64, so the two are told
  # apart by whether the text starts with "{".
  @key_file_format "abyssal-identity-enc-v1"
  @kdf "pbkdf2-hmac-sha256"
  @iterations 600_000
  @salt_bytes 16

  @doc "Iterations used for new encrypted key files (stored in the file too)."
  def kdf_iterations, do: @iterations

  @doc """
  Encrypts a private key under `passphrase` (PBKDF2-HMAC-SHA256 + AES-256-GCM)
  and returns the JSON text for the key file.

  Iterations default to #{@iterations} of HMAC-SHA256 (~0.4 s on this class of
  machine): paid once per unlock, not per signature. The count is recorded in
  the file, so raising the default later does not lock anyone out of keys
  written under the old one.
  """
  @spec encrypt_private(private_key(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def encrypt_private(private, passphrase, opts \\ [])

  def encrypt_private(_private, "", _opts), do: {:error, :empty_passphrase}

  def encrypt_private(private, passphrase, opts)
      when is_binary(private) and is_binary(passphrase) do
    if byte_size(private) != @private_key_bytes do
      {:error, {:identity_key_bad_size, nil, byte_size(private), @private_key_bytes}}
    else
      iterations = Keyword.get(opts, :iterations, @iterations)
      salt = :crypto.strong_rand_bytes(@salt_bytes)
      key = derive_key(passphrase, salt, iterations)
      {nonce, ciphertext} = AesGcm.encrypt(private, key)

      {:ok,
       Jason.encode!(
         %{
           "format" => @key_file_format,
           "cipher" => "aes-256-gcm",
           "kdf" => @kdf,
           "iterations" => iterations,
           "salt" => Base.encode64(salt),
           "nonce" => Base.encode64(nonce),
           "ciphertext" => Base.encode64(ciphertext)
         },
         pretty: true
       )}
    end
  end

  @doc """
  Decrypts an encrypted key file.

  A wrong passphrase and a tampered file are indistinguishable (AES-GCM
  cannot tell them apart) -- both are `{:error, :bad_passphrase}`; the field
  that would distinguish them is the one an attacker can rewrite.
  """
  @spec decrypt_private(String.t(), String.t()) :: {:ok, private_key()} | {:error, term()}
  def decrypt_private(json, passphrase) when is_binary(json) and is_binary(passphrase) do
    case Jason.decode(json) do
      {:ok, decoded} -> decrypt_envelope(decoded, passphrase)
      {:error, _} -> {:error, :identity_key_corrupt}
    end
  end

  defp decrypt_envelope(decoded, passphrase) do
    with :ok <- check_envelope(decoded),
         {:ok, salt} <- decode_field(decoded, "salt"),
         {:ok, nonce} <- decode_field(decoded, "nonce"),
         {:ok, ciphertext} <- decode_field(decoded, "ciphertext") do
      key = derive_key(passphrase, salt, decoded["iterations"])

      case AesGcm.decrypt(key, nonce, ciphertext) do
        {:ok, private} when byte_size(private) == @private_key_bytes -> {:ok, private}
        {:ok, _} -> {:error, :identity_key_corrupt}
        {:error, :decrypt_failed} -> {:error, :bad_passphrase}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "True when `text` is an encrypted key file rather than base64 of a raw key."
  @spec encrypted_key_file?(String.t()) :: boolean()
  def encrypted_key_file?(text) when is_binary(text) do
    String.starts_with?(String.trim_leading(text), "{")
  end

  @doc """
  Writes a private key file (mode 0600), encrypted under `passphrase` when
  one is given. `passphrase` nil/empty keeps the plaintext form.
  """
  @spec write_private(Path.t(), private_key(), String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def write_private(path, private, passphrase \\ nil, opts \\ []) when is_binary(private) do
    with {:ok, content} <- private_file_content(private, passphrase, opts) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
      File.chmod!(path, 0o600)
      :ok
    end
  end

  defp private_file_content(private, nil, _opts), do: {:ok, encode(private)}
  defp private_file_content(private, "", _opts), do: {:ok, encode(private)}

  defp private_file_content(private, passphrase, opts),
    do: encrypt_private(private, passphrase, opts)

  defp check_envelope(%{"format" => @key_file_format, "kdf" => @kdf, "iterations" => i})
       when is_integer(i) and i > 0,
       do: :ok

  defp check_envelope(_), do: {:error, :identity_key_corrupt}

  defp decode_field(decoded, name) do
    case decoded[name] do
      value when is_binary(value) ->
        case Base.decode64(value) do
          {:ok, bytes} -> {:ok, bytes}
          :error -> {:error, :identity_key_corrupt}
        end

      _ ->
        {:error, :identity_key_corrupt}
    end
  end

  defp derive_key(passphrase, salt, iterations) do
    :crypto.pbkdf2_hmac(:sha256, passphrase, salt, iterations, 32)
  end

  @doc """
  Loads a private key file and its sibling `.pub`, and checks that the two
  actually belong together.

  The private file may be plaintext (base64) or passphrase-encrypted; an
  encrypted one needs the passphrase from `:identity_passphrase` or
  `:identity_passphrase_file` and is otherwise `{:error, :identity_key_locked}`.

  The pair check is a real sign/verify probe rather than a length check:
  `:crypto` cannot derive the public key from an expanded private key, so
  the only way to know a mismatched pair (a copied private key next to
  someone else's public key, a truncated paste) is to sign something and
  verify it.
  """
  @spec load_private(Path.t()) ::
          {:ok, %{private: private_key(), public: public_key(), key_id: String.t()}}
          | {:error, term()}
  def load_private(path) do
    with {:ok, private} <- read_private_key(path),
         {:ok, public} <- read_key(path <> ".pub", @public_key_bytes),
         :ok <- check_pair(private, public) do
      warn_if_readable_by_others(path)
      {:ok, %{private: private, public: public, key_id: key_id(public)}}
    end
  end

  # An encrypted key file is unusable without the passphrase, and "unusable"
  # has to be a distinct error from "wrong passphrase" -- they send the
  # operator to different fixes.
  defp read_private_key(path) do
    case File.read(path) do
      {:ok, text} ->
        if encrypted_key_file?(text) do
          case configured_passphrase() do
            nil -> {:error, :identity_key_locked}
            passphrase -> decrypt_private(text, passphrase)
          end
        else
          decode_plaintext_private(text, path)
        end

      {:error, :enoent} ->
        {:error, {:identity_key_missing, path}}

      {:error, reason} ->
        {:error, {:identity_key_unreadable, path, reason}}
    end
  end

  defp decode_plaintext_private(text, path) do
    case decode(text) do
      {:ok, key} when byte_size(key) == @private_key_bytes ->
        {:ok, key}

      {:ok, key} ->
        {:error, {:identity_key_bad_size, path, byte_size(key), @private_key_bytes}}

      :error ->
        {:error, {:not_valid_base64, path}}
    end
  end

  # ABYSSAL_IDENTITY_PASSPHRASE first, else the contents of
  # ABYSSAL_IDENTITY_PASSPHRASE_FILE (a file, not an env var, is the form
  # worth preferring: /proc/<pid>/environ is readable by the same user, and
  # an env var also leaks into crash dumps and child processes).
  defp configured_passphrase do
    case Application.get_env(:abyssal, :identity_passphrase) do
      pass when is_binary(pass) and pass != "" ->
        pass

      _ ->
        case Application.get_env(:abyssal, :identity_passphrase_file) do
          path when is_binary(path) and path != "" ->
            case File.read(path) do
              {:ok, text} -> text |> String.trim_trailing("\n") |> String.trim_trailing("\r")
              {:error, _} -> nil
            end

          _ ->
            nil
        end
    end
  end

  # A warning, not a refusal: the key is usable either way, and refusing
  # would only turn a permissions slip into an outage. But it is the kind of
  # slip worth saying out loud -- the private key is the whole identity.
  defp warn_if_readable_by_others(path) do
    case File.stat(path) do
      {:ok, %{mode: mode}} when Bitwise.band(mode, 0o077) != 0 ->
        Logger.warning(
          "identity key #{path} is accessible to group/others " <>
            "(mode #{Integer.to_string(Bitwise.band(mode, 0o777), 8)}); chmod 600 it"
        )

      _ ->
        :ok
    end
  end

  defp read_key(path, expected_bytes) do
    case File.read(path) do
      {:ok, text} ->
        case decode(text) do
          {:ok, key} when byte_size(key) == expected_bytes ->
            {:ok, key}

          {:ok, key} ->
            {:error, {:identity_key_bad_size, path, byte_size(key), expected_bytes}}

          :error ->
            {:error, {:not_valid_base64, path}}
        end

      {:error, :enoent} ->
        {:error, {:identity_key_missing, path}}

      {:error, reason} ->
        {:error, {:identity_key_unreadable, path, reason}}
    end
  end

  defp check_pair(private, public) do
    probe = "abyssal identity key check"

    if verify(probe, sign(probe, private), public) do
      :ok
    else
      {:error, :identity_key_pair_mismatch}
    end
  end
end
