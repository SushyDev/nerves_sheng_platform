defmodule NervesSheng.KVBackend.File do
  @moduledoc """
  Persists Nerves.Runtime.KV to a plain key=value file on the writable rootfs.

  This device has no U-Boot environment block (real A/B is GPT/UFS-LUN
  based, not U-Boot env - see nerves_system_sheng/fwup.conf), so the stock
  Nerves.Runtime.KVBackend.UBootEnv backend can't be used. KVBackend.InMemory
  loses everything on reboot, which would silently defeat
  NervesSheng.ABUpdate's pending-slot/boot-attempt tracking - it needs to
  survive a reboot, and the rootfs (mounted rw, see board post-build.sh
  CMDLINE) already does.
  """

  @behaviour Nerves.Runtime.KVBackend

  @default_path "/data/nerves_sheng/kv.env"

  @impl Nerves.Runtime.KVBackend
  def load(options) do
    {:ok, read(path(options))}
  end

  @impl Nerves.Runtime.KVBackend
  def save(kv, options) do
    path = path(options)
    merged = Map.merge(read(path), kv)

    with :ok <- File.mkdir_p(Path.dirname(path)) do
      File.write(path, serialize(merged))
    end
  end

  defp path(options), do: Keyword.get(options, :path, @default_path)

  defp read(path) do
    case File.read(path) do
      {:ok, data} -> parse(data)
      {:error, _reason} -> %{}
    end
  end

  defp parse(data) do
    data
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, "=", parts: 2) do
        [key, value] -> Map.put(acc, key, value)
        _ -> acc
      end
    end)
  end

  defp serialize(kv), do: Enum.map_join(kv, "", fn {k, v} -> "#{k}=#{v}\n" end)
end
