defmodule NervesSheng.DataMount do
  @moduledoc """
  Mounts the `data` partition (see NervesSheng.ABUpdate.PartitionMigration)
  at /data. Called once at boot, before anything reads/writes there - the KV
  backend lives at /data/nerves_sheng/kv.env.

  Tolerant of the partition not existing or not being formatted yet: logs
  and continues rather than crashing boot, so a device that hasn't been
  through the one-time data.img fastboot provisioning step still boots
  (falling back to /data on the rootfs itself, same as before this existed).

  The shipped data.img is a small (e.g. 64MB), journal-less bootstrap image -
  fastboot always re-encodes transfers as Android sparse on this device
  regardless of the source file format, and something in the ABL-side
  sparse decoder corrupts an ext4 journal when one's present (reproduced
  twice, with two different image variants). Growing the filesystem to the
  partition's real size and adding the journal back both happen here, via
  local `resize2fs`/`tune2fs` on the unmounted device - never over USB, so
  the bug that corrupts a transferred journal doesn't apply. Both commands
  are no-ops if already done, so it's safe to run on every boot.
  """

  require Logger

  @mount_point "/data"
  # unbounded fsck could stall boot!/0 into nerves_heart's handshake timeout
  # (see nerves_sheng_edl_brick_2026_08_11.md) - timeout-guard like HardwareModules.load!/0.
  @fsck_timeout_ms 15_000

  @doc "Mounts the data partition at /data if not already mounted. Never raises."
  def mount do
    if mounted?() do
      :ok
    else
      do_mount()
    end
  end

  defp mounted? do
    File.read!("/proc/mounts") =~ " #{@mount_point} "
  end

  defp do_mount do
    with {:ok, device} <- resolve_device() do
      grow_and_add_journal(device)
      finish_mount(device)
    else
      {:error, reason} ->
        Logger.warning("DataMount: #{inspect(reason)} - /data will use the rootfs instead")
        {:error, reason}
    end
  end

  defp grow_and_add_journal(device) do
    task =
      Task.async(fn ->
        case System.cmd("tune2fs", ["-O", "has_journal", device], stderr_to_stdout: true) do
          {_, 0} -> :ok
          {output, code} -> Logger.warning("DataMount: tune2fs -O has_journal failed (#{code}): #{output}")
        end

        # tune2fs's on-the-fly journal creation leaves the block bitmap/free-count
        # out of sync (confirmed on hardware: kernel then refuses online resize
        # with "errors in the filesystem"). e2fsck clears it - fast no-op if
        # there's nothing to fix, so safe to run unconditionally every boot.
        case System.cmd("e2fsck", ["-fy", device], stderr_to_stdout: true) do
          {_, code} when code in [0, 1] -> :ok
          {output, code} -> Logger.warning("DataMount: e2fsck failed (#{code}): #{output}")
        end

        case System.cmd("resize2fs", [device], stderr_to_stdout: true) do
          {_, 0} -> :ok
          {output, code} -> Logger.warning("DataMount: resize2fs failed (#{code}): #{output}")
        end
      end)

    case Task.yield(task, @fsck_timeout_ms) do
      {:ok, _} ->
        :ok

      nil ->
        Logger.warning(
          "DataMount: tune2fs/e2fsck/resize2fs didn't finish within #{@fsck_timeout_ms}ms - " <>
            "abandoning it (whatever it started keeps running in the background)"
        )

        {:error, :timeout}
    end
  end

  defp finish_mount(device) do
    with :ok <- File.mkdir_p(@mount_point) do
      case System.cmd("mount", ["-t", "ext4", device, @mount_point], stderr_to_stdout: true) do
        {_, 0} ->
          Logger.info("DataMount: mounted #{device} at #{@mount_point}")
          :ok

        {output, code} ->
          Logger.warning(
            "DataMount: mount of #{device} failed (#{code}): #{output} - /data will use the rootfs instead"
          )

          {:error, :mount_failed}
      end
    else
      {:error, reason} ->
        Logger.warning("DataMount: #{inspect(reason)} - /data will use the rootfs instead")
        {:error, reason}
    end
  end

  defp resolve_device do
    {:ok, NervesSheng.ABUpdate.partition_device_for_partname("data")}
  rescue
    e -> {:error, Exception.message(e)}
  end
end
