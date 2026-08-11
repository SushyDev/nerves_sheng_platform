defmodule NervesSheng.ABUpdate do
  @moduledoc """
  Real Qualcomm-ABL A/B slot switching (see nerves_system_sheng/fwup.conf).

  boot_a/boot_b hold the kernel; rootfs_a/rootfs_b are now real, separate
  partitions too (see NervesSheng.ABUpdate.PartitionMigration). Two things
  about this device made the normal
  Nerves A/B assumptions not apply, both confirmed by direct inspection on
  real hardware rather than assumed:

  - `/dev/sdX` for the disk holding boot_a/boot_b is NOT stable across boots
    (observed sdd -> sde across one reboot), so the device path must be
    re-resolved via sysfs every time, never cached.
  - `androidboot.slot_suffix` is absent from /proc/cmdline on this boot
    flow, so the active slot is read directly from the GPT partition-attribute
    bit instead (byte offset 54 within each 128-byte entry - see
    nerves_system_sheng/fwup.conf for how that was derived).

  ## Confirm/revert safety net

  `apply/1` flips the GPT + boot-LUN immediately but marks the new slot
  "pending" rather than permanently trusted. `boot_check/0` (called once per
  boot, from `NervesSheng.Platform.boot!/0`) counts boots spent pending; after
  `@max_boot_attempts` without a `confirm/0` (see `NervesSheng.ABUpdate.Confirmer`,
  which calls it automatically after enough uptime), it reverts by
  raw-writing the previous slot's GPT blob (shipped on-target, no .fw file
  needed) and flipping the boot LUN back.

  This only catches an OTP release that boots but then crash-loops. A
  kernel/DTB that never gets far enough to run Elixir can't self-heal this
  way - there's no bootloader-side boot counting on this device, only this
  software one. A stuck device still needs a fastboot cable.
  """

  import Bitwise
  require Logger

  # Byte offsets of the AB-flag byte for boot_a/boot_b within the primary
  # GPT (LBA0 = byte 0): entries start at LBA2 (byte 8192), boot_a is entry
  # index 13, boot_b is entry index 43, AB_FLAG_OFFSET is 54 within each
  # 128-byte entry. 8192 + 13*128 + 54 = 9910, 8192 + 43*128 + 54 = 13750.
  @boot_a_attr_offset 9910
  @boot_b_attr_offset 13750
  @slot_active_bit 0x04

  # Same bytes fwup.conf's gpt-primary-slot-*.bin resources write, shipped
  # on-target so revert!/2 doesn't need an external .fw file.
  @gpt_blob_dir "/usr/share/nerves_sheng/gpt"

  @pending_slot_key "nerves_sheng_ab_pending_slot"
  @boot_attempts_key "nerves_sheng_ab_boot_attempts"
  @max_boot_attempts 3

  @doc "Resolves boot_a's current parent disk device, e.g. \"/dev/sde\". Re-run every time - not stable across boots."
  def disk_device, do: disk_device_for_partname("boot_a")

  @doc """
  Resolves the current parent disk device for any PARTNAME, e.g. "/dev/sda"
  for "userdata". Re-run every time - not stable across boots.

  Pure Elixir, no shell utilities: this device's busybox build has no
  `head`/`dirname`/`basename`/`readlink` (confirmed live - the shelled-out
  version of this that used to be here fails with "command not found" on
  real hardware). /dev/disk/by-partlabel/ also doesn't exist on this
  device's minimal rootfs, so resolution goes through
  /sys/class/block/*/uevent (PARTNAME=) instead.
  """
  def disk_device_for_partname(partname) do
    resolved = resolve_partname(partname)
    disk_name = resolved |> Path.dirname() |> Path.basename()
    "/dev/" <> disk_name
  end

  @doc """
  Resolves the partition device itself (not its parent disk) for any
  PARTNAME, e.g. "/dev/sda31" for "data". Re-run every time - not stable
  across boots (see disk_device_for_partname/1).
  """
  def partition_device_for_partname(partname) do
    "/dev/" <> Path.basename(resolve_partname(partname))
  end

  defp resolve_partname(partname) do
    uevent_file =
      Path.wildcard("/sys/class/block/*/uevent")
      |> Enum.find(fn f -> File.read!(f) =~ "PARTNAME=#{partname}\n" end) ||
        raise "No block device found with PARTNAME=#{partname}"

    part_sysfs_name = uevent_file |> Path.dirname() |> Path.basename()
    link_target = File.read_link!("/sys/class/block/#{part_sysfs_name}")
    Path.expand(link_target, "/sys/class/block")
  end

  @doc "Reads the real active slot directly from the GPT (cmdline's slot_suffix is not available on this boot flow)."
  def active_slot do
    disk = disk_device()
    {:ok, fd} = :file.open(disk, [:read, :binary])
    {:ok, <<a_attr>>} = :file.pread(fd, @boot_a_attr_offset, 1)
    {:ok, <<b_attr>>} = :file.pread(fd, @boot_b_attr_offset, 1)
    :file.close(fd)

    a_active = (a_attr &&& @slot_active_bit) != 0
    b_active = (b_attr &&& @slot_active_bit) != 0

    case {a_active, b_active} do
      {true, false} ->
        :a

      {false, true} ->
        :b

      other ->
        raise "Ambiguous GPT slot-active state on #{disk}: boot_a=0x#{Integer.to_string(a_attr, 16)} " <>
                "boot_b=0x#{Integer.to_string(b_attr, 16)} (#{inspect(other)}) - refusing to guess which slot to update"
    end
  end

  @doc "The slot NOT currently running - the correct OTA target."
  def target_slot do
    case active_slot() do
      :a -> :b
      :b -> :a
    end
  end

  @doc """
  Applies a prebuilt A/B firmware archive (built by scripts/build-ota.sh from
  nerves_system_sheng/fwup.conf) to the currently-inactive slot: flips the
  GPT so ABL boots it next, and flips the UFS boot-LUN selector to match.

  Both the GPT attribute state and the UFS bBootLunEn selector must agree
  before ABL will trust the new active slot - real `fastboot set_active`
  always updates both together, and a GPT-only write reliably left the
  device stuck in fastboot on reboot, confirmed on real hardware. Both
  writes now happen inside the same fwup transaction, via `execute()` in
  fwup.conf's on-finish (see that file) - not two separate host-side
  processes with a crash window between them.

  boot_a/boot_b/GPT live on a different physical UFS LUN than rootfs_a/
  rootfs_b (confirmed on hardware - boot_a's disk is ~2GB total, nowhere
  near enough for a 4GiB rootfs write), so fwup.conf writes rootfs.img via
  pipe_write() into `dd` targeting $ROOTFS_DISK instead of raw_write()
  against the -d device - still one fwup task/process. ROOTFS_DISK is
  passed as a real OS environment variable to the fwup process (not a
  fwup.conf ${...} - those only resolve at `fwup -c` time, before the
  target disk is even known), same re-resolve-every-boot requirement as
  disk_device/0 itself.

  On success, marks the target slot "pending" (see moduledoc) - it isn't
  trusted until `confirm/0` runs post-reboot.

  Does not reboot.
  """
  def apply(fw_path) when is_binary(fw_path) do
    disk = disk_device()
    target = target_slot()
    task = "upgrade.#{target}"
    rootfs_disk = disk_device_for_partname("rootfs_#{target}")

    with {:ok, fwup_output} <- run_fwup(disk, fw_path, task, rootfs_disk) do
      mark_pending(target)
      {:ok, target, fwup_output}
    end
  end

  @doc """
  precheck_callback for SSHSubsystemFwup (see config/target.exs) - lets
  `cat release.fw | ssh -s fwup` work despite ssh_subsystem_fwup normally
  assuming a fixed devpath/task, by resolving the real inactive slot fresh
  on every connection, same as apply/1 does for the manual path.

  Threads the resolved target into success_callback's args rather than
  letting ssh_finish/1 re-call target_slot/0 itself - fwup's upgrade.<slot>
  task flips the GPT as its last step, so target_slot/0 would read back the
  WRONG (now-active) slot if re-resolved after fwup exits.
  """
  def ssh_precheck do
    target = target_slot()

    {:ok,
     devpath: disk_device(),
     task: "upgrade.#{target}",
     fwup_env: [{"ROOTFS_DISK", disk_device_for_partname("rootfs_#{target}")}],
     success_callback: {__MODULE__, :ssh_finish, [target]}}
  end

  @doc "success_callback counterpart to apply/1: fwup already flipped the boot-LUN internally (see fwup.conf) by the time this runs, so just mark pending and reboot."
  def ssh_finish(target) do
    mark_pending(target)
    Nerves.Runtime.reboot()
  end

  defp run_fwup(disk, fw_path, task, rootfs_disk) do
    case System.cmd("fwup", ["-a", "-d", disk, "-i", fw_path, "-t", task, "-q", "--unsafe"],
           stderr_to_stdout: true,
           env: [{"ROOTFS_DISK", rootfs_disk}]
         ) do
      {output, 0} -> {:ok, output}
      {output, code} -> {:error, :fwup, code, output}
    end
  end

  @doc "Flips the UFS boot-LUN selector to :a or :b, verifying the write stuck. Does not touch the GPT."
  def set_boot_lun(slot) when slot in [:a, :b] do
    case System.cmd("ufs_boot_lun", ["write", Atom.to_string(slot)], stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, code} -> {:error, :boot_lun, code, output}
    end
  end

  @doc "Marks the current slot permanently trusted - clears pending/attempt state. Safe to call even if nothing is pending."
  def confirm do
    Nerves.Runtime.KV.put(%{@pending_slot_key => "", @boot_attempts_key => "0"})
    :ok
  end

  @doc """
  Run exactly once per boot, before anything touches the network or the rest
  of the supervision tree (see NervesSheng.Platform.boot!/0). If a slot switch from
  `apply/1` is still unconfirmed, counts this boot as an attempt and reverts
  once `@max_boot_attempts` is exceeded.

  Returns `:confirmed` (nothing pending, or pending state was stale),
  `:pending` (still within the attempt budget - caller should arrange a
  confirm/0 eventually), or `:reverted` (only returns if the revert write
  itself failed before it could reboot - normally this reboots and never
  returns).
  """
  def boot_check do
    case Nerves.Runtime.KV.get(@pending_slot_key) do
      pending when pending in [nil, ""] ->
        :confirmed

      pending_str ->
        pending = String.to_existing_atom(pending_str)

        if active_slot() == pending do
          count_attempt_or_revert(pending)
        else
          # Active slot doesn't match what apply/1 switched to - nothing
          # coherent to confirm or revert. Clear stale state rather than guess.
          confirm()
          :confirmed
        end
    end
  end

  defp count_attempt_or_revert(pending) do
    attempts = boot_attempts() + 1
    Nerves.Runtime.KV.put(@boot_attempts_key, Integer.to_string(attempts))

    if attempts >= @max_boot_attempts do
      revert!(pending)
      :reverted
    else
      :pending
    end
  end

  defp boot_attempts do
    case Nerves.Runtime.KV.get(@boot_attempts_key) do
      n when n in [nil, ""] -> 0
      n -> String.to_integer(n)
    end
  end

  defp mark_pending(slot) do
    Nerves.Runtime.KV.put(%{@pending_slot_key => Atom.to_string(slot), @boot_attempts_key => "0"})
  end

  # Mirrors fwup.conf's meta-*/NERVES_FW_APPLICATION_PART0_* defines. Genesis
  # fastboot flash bypasses fwup, so kv.env never gets these - MOTD showed
  # "unknown 0.0.0". No-op once nerves_fw_active is set (real fwup runs own it after).
  @doc "Seeds nerves_fw_* KV metadata for the active slot if fwup never wrote it."
  def ensure_active_metadata! do
    if Nerves.Runtime.KV.get("nerves_fw_active") in [nil, ""] do
      slot = Atom.to_string(active_slot())
      version = Application.spec(:nerves_sheng, :vsn) |> to_string()

      Nerves.Runtime.KV.put(%{
        "nerves_fw_active" => slot,
        "#{slot}.nerves_fw_uuid" => random_uuid(),
        "#{slot}.nerves_fw_product" => "nerves_sheng",
        "#{slot}.nerves_fw_description" => "Xiaomi Pad 6S Pro (sheng) Nerves firmware",
        "#{slot}.nerves_fw_version" => version,
        "#{slot}.nerves_fw_author" => "SushyDev",
        "#{slot}.nerves_fw_platform" => "xiaomi_sheng",
        "#{slot}.nerves_fw_architecture" => "aarch64",
        # mount point, not PARTLABEL=data - no /dev/disk/by-partlabel/ on
        # this device, so NervesMOTD's `df -Pm <devpath>` can't resolve it.
        "#{slot}.nerves_fw_application_part0_devpath" => "/data",
        "#{slot}.nerves_fw_application_part0_fstype" => "ext4",
        "#{slot}.nerves_fw_application_part0_target" => "/data"
      })

      Logger.info("ABUpdate: seeded nerves_fw_* metadata for slot #{slot} (genesis flash had none)")
    end

    :ok
  rescue
    e ->
      Logger.warning("ABUpdate: failed to seed active metadata: #{Exception.message(e)}")
      :ok
  end

  # UUID v4 - real fwup-applied updates get one automatically; genesis flash
  # needs its own so NervesMOTD's firmware_id/0 (nerves_fw_uuid lookup)
  # doesn't show "unknown". Only used for display (a nickname derived from
  # the first two bytes), so version/variant bits don't need to be exact -
  # set anyway for a well-formed-looking UUID.
  defp random_uuid do
    <<b0, b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11, b12, b13, b14, b15>> =
      :crypto.strong_rand_bytes(16)

    b6 = Bitwise.band(b6, 0x0F) ||| 0x40
    b8 = Bitwise.band(b8, 0x3F) ||| 0x80

    [b0, b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11, b12, b13, b14, b15]
    |> Enum.map_join(&(Integer.to_string(&1, 16) |> String.pad_leading(2, "0")))
    |> then(fn hex ->
      [p1, p2, p3, p4, p5] =
        for {start, len} <- [{0, 8}, {8, 4}, {12, 4}, {16, 4}, {20, 12}],
            do: String.slice(hex, start, len)

      Enum.join([p1, p2, p3, p4, p5], "-")
    end)
    |> String.downcase()
  end

  # Shells out to ab_ops instead of duplicating the pwrite/CRC-repair logic
  # here - two implementations of the same GPT write drift (see
  # nerves_sheng_edl_brick_2026_08_11.md: a raw byte patch without
  # recomputing entries_crc32 is exactly how this device got bricked).
  # ab_ops already runs this pre-Erlang too (pre-erlang-init.sh) - this is
  # a harmless, idempotent re-run once the app has actually booted.
  def mark_boot_successful do
    case System.cmd("ab_ops", ["validate"], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {output, code} -> Logger.warning("ABUpdate: ab_ops validate failed (#{code}): #{output}")
    end

    :ok
  rescue
    e ->
      Logger.warning("ABUpdate: failed to mark boot successful: #{Exception.message(e)}")
      :ok
  end

  defp revert!(bad_slot) do
    good_slot = if bad_slot == :a, do: :b, else: :a
    disk = disk_device()

    Logger.error(
      "ABUpdate: slot #{bad_slot} failed to confirm after #{@max_boot_attempts} boots - reverting to #{good_slot}"
    )

    # stale gpt-primary-slot-*.bin bricked the device once already - see
    # nerves_sheng_edl_brick_2026_08_11.md. Refuse to write it blind.
    case System.cmd("ab_ops", ["verify-boot-gpt"], stderr_to_stdout: true) do
      {_, 0} ->
        write_gpt(good_slot, disk)
        {:ok, _} = set_boot_lun(good_slot)
        confirm()
        Nerves.Runtime.reboot()

      {output, _} ->
        Logger.error("ABUpdate: revert aborted, GPT blob is stale: #{output}")
        :error
    end
  end

  defp write_gpt(slot, disk) do
    blob = File.read!(Path.join(@gpt_blob_dir, "gpt-primary-slot-#{slot}.bin"))
    {:ok, fd} = :file.open(disk, [:read, :write, :binary])
    :ok = :file.pwrite(fd, 0, blob)
    :ok = :file.sync(fd)
    :file.close(fd)
  end
end
