enum TerminalScripts {
    static let ghostty = """
    on run argv
      set surfaceID to item 1 of argv
      set workDir to item 2 of argv
      set resumeShellCmd to item 3 of argv
      if application id "com.mitchellh.ghostty" is running then
        tell application id "com.mitchellh.ghostty"
          if (exists (terminal id surfaceID)) then
            focus (terminal id surfaceID)
            activate
            return "focused:" & surfaceID
          end if
        end tell
      end if
      if resumeShellCmd is "" then error "原 Ghostty 分屏已关闭。"
      tell application id "com.mitchellh.ghostty"
        activate
        set cfg to new surface configuration
        if workDir is not "" then set initial working directory of cfg to workDir
        set initial input of cfg to resumeShellCmd & linefeed
        if (count of windows) > 0 then
          set t to new tab in front window with configuration cfg
          return "reopened:" & (id of focused terminal of t)
        else
          set w to new window with configuration cfg
          return "reopened:" & (id of focused terminal of selected tab of w)
        end if
      end tell
    end run
    """

    static let iterm = """
    on run argv
      set targetGuid to item 1 of argv
      set resumeShellCmd to item 2 of argv
      if application id "com.googlecode.iterm2" is running then
        tell application id "com.googlecode.iterm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if id of s is targetGuid then
                  select w
                  select t
                  select s
                  activate
                  return "focused:" & (id of s)
                end if
              end repeat
            end repeat
          end repeat
        end tell
      end if
      if resumeShellCmd is "" then error "原 iTerm2 分屏已关闭。"
      tell application id "com.googlecode.iterm2"
        activate
        if (count of windows) > 0 then
          set newTab to (create tab with default profile in current window)
          set newSession to current session of newTab
        else
          set newWin to (create window with default profile)
          set newSession to current session of newWin
        end if
        tell newSession to write text resumeShellCmd
        return "reopened:w0t0p0:" & (id of newSession)
      end tell
    end run
    """
}
