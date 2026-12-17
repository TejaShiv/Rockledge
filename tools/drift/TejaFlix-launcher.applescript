-- TejaFlix launcher
--
-- One window, two services. `display dialog` tops out at three buttons and
-- cannot do rows, so the actions are a list instead, each labelled with the
-- service it belongs to, and the title carries the live state of both.

set driftScript to "/Users/tejas/Projects/Personal/tally/tools/drift/drift"
set flixBinary to "/Users/tejas/Applications/TejaFlix/TejaFlix"

on isRunning(pattern)
	set hit to do shell script "/usr/bin/pgrep -f " & quoted form of pattern & " > /dev/null 2>&1 && echo yes || echo no"
	return hit is "yes"
end isRunning

set flixOn to isRunning("Applications/TejaFlix/TejaFlix")
set driftOn to isRunning("tools/drift/driftd.py")

if flixOn then
	set flixState to "running"
else
	set flixState to "stopped"
end if

if driftOn then
	set driftState to "running"
else
	set driftState to "stopped"
end if

set actions to {"TejaFlix   ▶  Start", "TejaFlix   ⏹  Stop", "drift   ▶  Start", "drift   ⏹  Stop"}

set picked to choose from list actions ¬
	with title "TejaFlix" ¬
	with prompt "TejaFlix: " & flixState & "        drift: " & driftState ¬
	OK button name "Go" ¬
	cancel button name "Close" ¬
	without multiple selections allowed

if picked is false then return

set choice to item 1 of picked

if choice is item 1 of actions then
	do shell script quoted form of flixBinary & " > /dev/null 2>&1 &"
	display notification "TejaFlix starting" with title "TejaFlix"

else if choice is item 2 of actions then
	do shell script "pkill -f " & quoted form of "Applications/TejaFlix/TejaFlix" & "; exit 0"
	display notification "TejaFlix stopped" with title "TejaFlix"

else if choice is item 3 of actions then
	-- Backgrounded: start waits for the tunnel, which takes about half a
	-- minute, and the dialog should not sit there for it.
	do shell script quoted form of driftScript & " start > /dev/null 2>&1 &"
	display notification "drift starting — about 30 seconds" with title "drift"

else if choice is item 4 of actions then
	do shell script quoted form of driftScript & " stop > /dev/null 2>&1"
	display notification "drift stopped — phone back on its real location" with title "drift"
end if
