defmodule NervesSheng.ABUpdate.PartitionMigration do
  @moduledoc """
  ONE-TIME migration: splits the single `userdata` GPT partition on LUN0
  into rootfs_a/rootfs_b/data. See
  nerves_system_sheng/board/xiaomi_sheng/gpt/generate-userdata-gpt.py for
  how the replacement GPT bytes were computed from a real captured GPT off
  this exact device, and validate-userdata-gpt.py for how they were
  checked before ever being written anywhere. Cross-checked against the
  live device's own /proc/partitions, /sys/class/block, and dmesg - all
  three agree exactly with the generated layout.

  Only rewrites the GPT partition TABLE (primary + backup, ~32KB total) -
  never touches or moves filesystem bytes, so it's safe to run while the
  current rootfs is mounted/active: the kernel already scanned the old
  table at boot and keeps using that cached mapping until the next reboot,
  and the new rootfs_a entry starts at the exact same LBA the current
  `userdata` partition already starts at (the live filesystem is ~975MB,
  confirmed via `df`, well within the new 4GiB bound).

  Backup GPT on this device is already invalid before this ever runs
  (`dmesg`: "Alternate GPT is invalid, using primary GPT") - the kernel
  already tolerates and ignores a broken backup today. Writing a correct
  one here is a strict improvement, not a new risk.

  rootfs_b and data are left as raw, unformatted space after this runs -
  they need fastboot-flashed images before they're usable (see
  OTA_UPDATE_GUIDE.md's migration procedure). This module does not reboot
  or touch fastboot.

  ## GPT blob can go stale

  The blob preserves untouched entries byte-for-byte from capture time - if
  the live GPT changes after (stock restore, etc), those entries go wrong
  silently. Bricked the device once (see nerves_sheng_edl_brick_2026_08_11.md).
  `plan/1` now cross-checks disk_guid + untouched entries against the live
  GPT and refuses on mismatch - still recapture the blob after any real GPT change.
  """

  require Logger

  @primary_bytes_expected 24576
  @backup_bytes_expected 8192
  @sector_size 4096

  @doc "Prints what run/0 would do, and runs every safety check, without writing anything. Always do this first."
  def dry_run(gpt_dir \\ default_gpt_dir()) do
    {disk, primary, backup, backup_offset} = plan(gpt_dir)
    IO.puts("disk: #{disk}")
    IO.puts("primary GPT: #{byte_size(primary)} bytes @ offset 0")
    IO.puts("backup GPT: #{byte_size(backup)} bytes @ offset #{backup_offset}")
    :ok
  end

  @doc "Actually rewrites the GPT. Run dry_run/0 first. Does not reboot."
  def run(gpt_dir \\ default_gpt_dir()) do
    {disk, primary, backup, backup_offset} = plan(gpt_dir)

    Logger.warning("PartitionMigration: rewriting LUN0 GPT on #{disk} - irreversible without a backup")

    {:ok, fd} = :file.open(disk, [:read, :write, :binary])
    :ok = :file.pwrite(fd, 0, primary)
    :ok = :file.pwrite(fd, backup_offset, backup)
    :ok = :file.sync(fd)
    :file.close(fd)

    Logger.warning(
      "PartitionMigration: GPT rewritten on #{disk}. Reboot to fastboot next to provision " <>
        "rootfs_b/data - see OTA_UPDATE_GUIDE.md."
    )

    :ok
  end

  defp plan(gpt_dir) do
    disk = NervesSheng.ABUpdate.disk_device_for_partname("userdata")
    primary = File.read!(Path.join(gpt_dir, "gpt-userdata-primary.bin"))
    backup = File.read!(Path.join(gpt_dir, "gpt-userdata-backup.bin"))

    if byte_size(primary) != @primary_bytes_expected or byte_size(backup) != @backup_bytes_expected do
      raise "GPT blob size mismatch - regenerate from board/xiaomi_sheng/gpt/generate-userdata-gpt.py"
    end

    live_disk_bytes = disk_byte_size(disk)
    blob_disk_bytes = (alt_lba_from_primary(primary) + 1) * @sector_size

    unless live_disk_bytes == blob_disk_bytes do
      raise "Live disk size (#{live_disk_bytes} bytes) doesn't match what the GPT blob was built for " <>
              "(#{blob_disk_bytes} bytes) - refusing to apply. This blob was generated for a " <>
              "different device/unit than the one currently connected."
    end

    assert_live_gpt_matches_blob!(disk, primary)

    backup_offset = live_disk_bytes - byte_size(backup)
    {disk, primary, backup, backup_offset}
  end

  # disk_guid + untouched entries must match the live disk, or the blob is stale.
  defp assert_live_gpt_matches_blob!(disk, blob_primary) do
    {:ok, fd} = :file.open(disk, [:read, :binary])
    {:ok, live_header} = :file.pread(fd, @sector_size, @sector_size)
    {:ok, live_entries} = :file.pread(fd, @sector_size * 2, @sector_size)
    :file.close(fd)

    blob_header = :binary.part(blob_primary, @sector_size, @sector_size)
    blob_entries = :binary.part(blob_primary, @sector_size * 2, @sector_size)

    live_guid = :binary.part(live_header, 56, 16)
    blob_guid = :binary.part(blob_header, 56, 16)

    unless live_guid == blob_guid do
      raise "Live disk_guid (#{Base.encode16(live_guid)}) doesn't match the GPT blob's " <>
              "(#{Base.encode16(blob_guid)}) - this blob was captured from a different point in " <>
              "this device's history (e.g. before a stock firmware restore). Recapture with " <>
              "generate-userdata-gpt.py against the device's CURRENT live GPT before retrying."
    end

    zero_entry = <<0::unit(8)-size(128)>>

    for i <- 0..31 do
      off = i * 128
      live_entry = :binary.part(live_entries, off, 128)
      blob_entry = :binary.part(blob_entries, off, 128)

      unless live_entry == blob_entry do
        # only userdata (-> rootfs_a) and free slots (-> rootfs_b/data) may differ
        live_name = entry_name(live_entry)

        unless live_entry == zero_entry or live_name == "userdata" do
          raise "Live GPT entry #{i} (#{inspect(live_name)}) differs from the blob's, and isn't one " <>
                  "of the entries this migration means to change - this blob is stale. Recapture " <>
                  "with generate-userdata-gpt.py against the device's CURRENT live GPT before retrying."
        end
      end
    end

    :ok
  end

  defp entry_name(entry_bytes) do
    entry_bytes
    |> :binary.part(56, 72)
    |> :unicode.characters_to_binary({:utf16, :little}, :utf8)
    |> String.split(<<0>>, parts: 2)
    |> List.first()
  end

  # alt_lba lives 32 bytes into the GPT header, which starts at byte
  # @sector_size (LBA1) within the primary blob (MBR occupies LBA0).
  defp alt_lba_from_primary(primary_bytes) do
    <<alt_lba::little-64>> = :binary.part(primary_bytes, @sector_size + 32, 8)
    alt_lba
  end

  defp disk_byte_size(disk) do
    disk_name = Path.basename(disk)
    {:ok, size_str} = File.read("/sys/class/block/#{disk_name}/size")
    String.to_integer(String.trim(size_str)) * 512
  end

  defp default_gpt_dir, do: "/usr/share/nerves_sheng/gpt"
end
