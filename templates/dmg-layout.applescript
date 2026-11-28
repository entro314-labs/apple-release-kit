-- dmg-layout.applescript: Finder window layout for a mounted, read-write DMG.
--
-- Called by scripts/make-dmg.sh; every value arrives as an argument (nothing here is
-- rewritten with sed/perl, so names with quotes, slashes or spaces are safe):
--
--   osascript dmg-layout.applescript VOLNAME APPITEM WIN_X WIN_Y WIN_W WIN_H \
--       ICON_SIZE TEXT_SIZE APP_X APP_Y LINK_X LINK_Y BACKGROUND
--
-- VOLNAME     Finder disk name (the volume name; must be the only mounted disk with that name)
-- APPITEM     name of the app item on the volume, e.g. "Example.app"
-- WIN_*       window bounds origin and size in points (bounds include the title bar)
-- *_X/*_Y     icon centres in points, relative to the window content
-- BACKGROUND  file name inside the volume's .background folder, or "" for none
--
-- Finder persists the layout in .DS_Store on the volume. It writes that file
-- asynchronously, so the caller waits for it before detaching.
on run argv
	if (count of argv) is not 13 then error "dmg-layout: expected 13 arguments, got " & (count of argv)
	set volName to item 1 of argv
	set appItem to item 2 of argv
	set winX to (item 3 of argv) as integer
	set winY to (item 4 of argv) as integer
	set winW to (item 5 of argv) as integer
	set winH to (item 6 of argv) as integer
	set iconSize to (item 7 of argv) as integer
	set textSize to (item 8 of argv) as integer
	set appX to (item 9 of argv) as integer
	set appY to (item 10 of argv) as integer
	set linkX to (item 11 of argv) as integer
	set linkY to (item 12 of argv) as integer
	set bgName to item 13 of argv

	-- Fail instead of hanging forever when Finder does not answer (no GUI session, Automation prompt).
	with timeout of 120 seconds
		tell application "Finder"
			-- hdiutil attach returns before Finder has registered the volume.
			set waited to 0
			repeat until (exists disk volName)
				if waited > 30 then error "dmg-layout: Finder never saw disk " & volName
				delay 1
				set waited to waited + 1
			end repeat

			tell disk volName
				-- Finder ignores icon view options (icon size, background) set on a window it
				-- creates for the first time: open it once in icon view, close, then style it.
				open
				set current view of container window to icon view
				delay 1
				close
				open
				set current view of container window to icon view
				set toolbar visible of container window to false
				set statusbar visible of container window to false
				set bounds of container window to {winX, winY, winX + winW, winY + winH}

				set opts to icon view options of container window
				set arrangement of opts to not arranged
				set icon size of opts to iconSize
				set text size of opts to textSize
				if bgName is not "" then set background picture of opts to file (".background:" & bgName)

				set position of item appItem of container window to {appX, appY}
				set position of item "Applications" of container window to {linkX, linkY}
				set extension hidden of item appItem to true

				-- Close/reopen and nudge the bounds so Finder flushes the final state to .DS_Store.
				close
				open
				-- Read back: when Finder drops the view options it does so silently.
				set appliedSize to (icon size of (icon view options of container window)) as integer
				if appliedSize is not iconSize then error "dmg-layout: Finder kept icon size " & appliedSize & " instead of " & iconSize
				update without registering applications
				delay 1
				set bounds of container window to {winX, winY, winX + winW - 10, winY + winH - 10}
				delay 1
				set bounds of container window to {winX, winY, winX + winW, winY + winH}
				delay 2
				close
			end tell
		end tell
	end timeout
end run
