defmodule Abyssal.Datasets.ReaderTest do
  # Not async: the timeout case below changes :read_timeout_ms in the app env,
  # which is global to the VM.
  use ExUnit.Case, async: false

  alias Abyssal.Datasets.Reader

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "root")
    File.mkdir_p!(Path.join(root, "sub"))
    File.write!(Path.join(root, "hello.txt"), "hello world")
    File.write!(Path.join(root, "sub/nested.txt"), "nested")
    File.write!(Path.join(tmp, "outside.txt"), "secret")
    {:ok, root: root}
  end

  test "whole file from offset zero", %{root: root} do
    assert {:ok, "hello world", true} = Reader.read_range(root, "hello.txt", 0, 11)
  end

  test "non-zero offset, not reaching eof", %{root: root} do
    assert {:ok, "lo w", false} = Reader.read_range(root, "hello.txt", 3, 4)
  end

  test "a length past the end is truncated and eof", %{root: root} do
    assert {:ok, "world", true} = Reader.read_range(root, "hello.txt", 6, 100)
  end

  test "an offset at or past the end is empty and eof", %{root: root} do
    assert {:ok, "", true} = Reader.read_range(root, "hello.txt", 11, 5)
    assert {:ok, "", true} = Reader.read_range(root, "hello.txt", 50, 5)
  end

  test "nested entries and a leading slash resolve inside root", %{root: root} do
    assert {:ok, "nested", true} = Reader.read_range(root, "sub/nested.txt", 0, 6)
    assert {:ok, "nested", true} = Reader.read_range(root, "/sub/nested.txt", 0, 6)
  end

  test "a length over the cap is rejected without touching the filesystem" do
    assert {:error, :length_too_large} =
             Reader.read_range("/nonexistent", "x", 0, Reader.max_read_length() + 1)
  end

  test "entry paths escaping root are rejected", %{root: root} do
    assert {:error, :invalid_entry_path} = Reader.read_range(root, "../outside.txt", 0, 6)
    assert {:error, :invalid_entry_path} = Reader.read_range(root, "sub/../../outside.txt", 0, 6)
    assert {:error, :invalid_entry_path} = Reader.read_range(root, "", 0, 6)
  end

  test "a symlink pointing outside root is rejected", %{root: root, tmp_dir: tmp} do
    File.ln_s!(Path.join(tmp, "outside.txt"), Path.join(root, "link.txt"))
    assert {:error, :invalid_entry_path} = Reader.read_range(root, "link.txt", 0, 6)
  end

  test "a missing entry is :enoent and a directory is :eisdir", %{root: root} do
    assert {:error, :enoent} = Reader.read_range(root, "nope.txt", 0, 1)
    assert {:error, :eisdir} = Reader.read_range(root, "sub", 0, 1)
  end

  # A corrupt DwarFS block makes a FUSE read hang instead of failing, so a
  # pread that outlives the deadline has to come back as an error rather
  # than pinning the caller forever. 32 MiB is well past a 1 ms deadline on
  # any machine, so the timeout path is what runs here -- the point is that
  # the deadline is enforced at all, not how fast the disk is.
  test "a pread that outlives the configured deadline returns :read_timeout", %{root: root} do
    File.write!(Path.join(root, "big.bin"), :binary.copy(<<0>>, 32 * 1024 * 1024))

    previous = Application.fetch_env(:abyssal, :read_timeout_ms)
    Application.put_env(:abyssal, :read_timeout_ms, 1)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:abyssal, :read_timeout_ms, value)
        :error -> Application.delete_env(:abyssal, :read_timeout_ms)
      end
    end)

    assert {:error, :read_timeout} =
             Reader.read_range(root, "big.bin", 0, 32 * 1024 * 1024)
  end

  test "a normal read is unaffected by the deadline", %{root: root} do
    assert {:ok, "hello world", true} = Reader.read_range(root, "hello.txt", 0, 11)
  end
end
