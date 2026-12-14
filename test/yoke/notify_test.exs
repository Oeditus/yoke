defmodule Yoke.NotifyTest do
  use ExUnit.Case, async: false

  alias Yoke.Notify

  describe "ring_bell/1" do
    test "writes ASCII BEL character via the configured writer" do
      parent = self()
      writer = fn data -> send(parent, {:bell, data}) end

      assert :ok = Notify.ring_bell(bell_writer: writer)
      assert_received {:bell, "\a"}
    end
  end

  describe "build_notification_command/4" do
    test "macOS prefers terminal-notifier and falls back to osascript" do
      finder_both = fn
        "terminal-notifier" -> "/opt/homebrew/bin/terminal-notifier"
        "osascript" -> "/usr/bin/osascript"
        _ -> nil
      end

      assert {:ok, "/opt/homebrew/bin/terminal-notifier", ["-title", "Yoke", "-message", "Done"]} =
               Notify.build_notification_command({:unix, :darwin}, "Yoke", "Done", finder_both)

      finder_osa = fn
        "osascript" -> "/usr/bin/osascript"
        _ -> nil
      end

      assert {:ok, "/usr/bin/osascript", ["-e", script]} =
               Notify.build_notification_command(
                 {:unix, :darwin},
                 ~s(Yoke "Title"),
                 "Line 1\nLine 2",
                 finder_osa
               )

      assert script == ~s(display notification "Line 1 Line 2" with title "Yoke \\"Title\\"")

      assert {:error, :no_notifier} =
               Notify.build_notification_command({:unix, :darwin}, "Yoke", "Done", fn _ -> nil end)
    end

    test "Linux selects notify-send, kdialog, zenity, or WSL powershell.exe in order" do
      notify_send_finder = fn
        "notify-send" -> "/usr/bin/notify-send"
        _ -> nil
      end

      assert {:ok, "/usr/bin/notify-send", ["--app-name=Yoke", "Title", "Body"]} =
               Notify.build_notification_command(
                 {:unix, :linux},
                 "Title",
                 "Body",
                 notify_send_finder
               )

      kdialog_finder = fn
        "kdialog" -> "/usr/bin/kdialog"
        _ -> nil
      end

      assert {:ok, "/usr/bin/kdialog", ["--title", "Title", "--passivepopup", "Body", "5"]} =
               Notify.build_notification_command({:unix, :linux}, "Title", "Body", kdialog_finder)

      zenity_finder = fn
        "zenity" -> "/usr/bin/zenity"
        _ -> nil
      end

      assert {:ok, "/usr/bin/zenity", ["--notification", "--text", "Title: Body"]} =
               Notify.build_notification_command({:unix, :linux}, "Title", "Body", zenity_finder)

      wsl_finder = fn
        "powershell.exe" -> "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"
        _ -> nil
      end

      assert {:ok, "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe", args} =
               Notify.build_notification_command({:unix, :linux}, "Title", "Body", wsl_finder)

      assert "-Command" in args

      assert {:error, :no_notifier} =
               Notify.build_notification_command({:unix, :linux}, "Title", "Body", fn _ -> nil end)
    end

    test "Windows uses PowerShell and escapes single quotes safely" do
      win_finder = fn
        "powershell.exe" -> "C:\\Windows\\System32\\powershell.exe"
        _ -> nil
      end

      assert {:ok, "C:\\Windows\\System32\\powershell.exe", args} =
               Notify.build_notification_command(
                 {:win32, :nt},
                 "Yoke's Alert",
                 "User's input\nneeded",
                 win_finder
               )

      script = List.last(args)
      assert script =~ "Yoke''s Alert"
      assert script =~ "User''s input needed"
      assert script =~ "ShowBalloonTip"
    end
  end

  describe "notify_input_needed/2 and notify_run_done/3" do
    test "rings bell and invokes OS notifier when forced" do
      parent = self()
      bell_writer = fn data -> send(parent, {:bell, data}) end

      finder = fn
        "notify-send" -> "/usr/bin/notify-send"
        _ -> nil
      end

      runner = fn exec, args, _opts ->
        send(parent, {:cmd, exec, args})
        {"", 0}
      end

      opts = [
        force: true,
        sync: true,
        bell: true,
        desktop: true,
        os_type: {:unix, :linux},
        bell_writer: bell_writer,
        find_executable: finder,
        cmd_runner: runner
      ]

      assert :ok = Notify.notify_input_needed("Approve tool call?", opts)
      assert_received {:bell, "\a"}

      assert_received {:cmd, "/usr/bin/notify-send",
                       ["--app-name=Yoke", "Yoke — Input Needed", "Approve tool call?"]}

      assert :ok = Notify.notify_run_done(:ok, "All tests passed.", opts)
      assert_received {:bell, "\a"}

      assert_received {:cmd, "/usr/bin/notify-send",
                       ["--app-name=Yoke", "Yoke — Run Complete", "All tests passed."]}

      assert :ok = Notify.notify_run_done(:error, "API timeout", opts)
      assert_received {:bell, "\a"}

      assert_received {:cmd, "/usr/bin/notify-send",
                       ["--app-name=Yoke", "Yoke — Run Failed", "API timeout"]}
    end

    test "respects bell: false and desktop: false options" do
      parent = self()
      bell_writer = fn data -> send(parent, {:bell, data}) end
      finder = fn _ -> "/usr/bin/notify-send" end

      runner = fn exec, args, _opts ->
        send(parent, {:cmd, exec, args})
        {"", 0}
      end

      assert :ok =
               Notify.notify_run_done(:ok, "Done",
                 force: true,
                 sync: true,
                 bell: false,
                 desktop: true,
                 os_type: {:unix, :linux},
                 bell_writer: bell_writer,
                 find_executable: finder,
                 cmd_runner: runner
               )

      refute_received {:bell, _}
      assert_received {:cmd, "/usr/bin/notify-send", _}

      assert :ok =
               Notify.notify_run_done(:ok, "Done",
                 force: true,
                 sync: true,
                 bell: true,
                 desktop: false,
                 os_type: {:unix, :linux},
                 bell_writer: bell_writer,
                 find_executable: finder,
                 cmd_runner: runner
               )

      assert_received {:bell, "\a"}
      refute_received {:cmd, _, _}
    end

    test "is suppressed by default in tests when :notifications_enabled is false" do
      parent = self()
      bell_writer = fn data -> send(parent, {:bell, data}) end

      assert :ok =
               Notify.notify_input_needed("Should not fire",
                 sync: true,
                 bell_writer: bell_writer
               )

      refute_received {:bell, _}
    end
  end
end
