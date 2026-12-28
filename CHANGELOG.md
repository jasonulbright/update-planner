# Changelog

All notable changes to Update Planner are documented in this file.

## [Unreleased]

### Fixed

- Never remove or change the capture lock of another owner.
- Stop a guide capture that loses its lock, and keep other files.
- Clean up without an error when the capture lock file is removed.
- Keep app run output out of the guard tests.
- Remove test stubs correctly in Windows PowerShell 5.1.

## [2026.12.26.0028] - 2026-12-26

## 1 deadline check now uses the setting

### Fixed

- Use the DeadlineMarginMinutes setting for the deadline check of the command-line script. Before, the script always used 60 minutes.

## [2026.12.25.0027] - 2026-12-25

## 4 live-site test flows added

### Added

- Add live-site tests for the plan, dry run and deploy flows.
- Mark the tests of the full test tier.

## [2026.12.24.0026] - 2026-12-24

## 8 changes stop plans that miss a wave deadline

### Changed

- Refuse to apply a plan when a wave deadline is less than 60 minutes away.
- Name the wave and its deadline in the refusal message.
- Compute the wave dates again from the plan inputs when you confirm and apply.
- Apply the same date check to plans that you open from a saved file.
- Show the available time and the deadline of each wave in the confirm dialog.
- Add the DeadlineMarginMinutes setting to change the 60 minute margin.

### Fixed

- Restart the tool correctly when its folder name has a space.
- Update the shared library SuiteCommon to 2026.12.23.0150.

## [2026.12.19.0025] - 2026-12-19

## Report labels and file types use Title Case

### Changed

- Write save dialog file types and report field labels in Title Case.
- Update the guide images.
- Update the shared library.

## [2026.12.14.0024] - 2026-12-14

## The guide images show the current application

### Changed

- Retake the guide images with the current application.

## [2026.12.12.0023] - 2026-12-12

## WSUS synchronization error codes with their text

### Changed

- Update the shared library copy. It can give the text of an error code.
- The reports show a WSUS synchronization error code other than 0 as hexadecimal, with the text of the code when it is known.
- The JSON export adds the field `LastSyncErrorText` and keeps the number.

## [2026.12.12.0022] - 2026-12-12

## 19 tooltips reworded or added in Update Planner

### Changed

- Reword 9 tooltips so they use the same words as the other tools.
- Add tooltips to 10 controls that had none.
- Say "dialog" in the tips of the dialog buttons.

## [2026.12.07.0021] - 2026-12-07

## 0 internal references left in the lexicon copy

### Changed

- Remove internal references from the lexicon copy.
- Load the shared library under a portable PowerShell 7.

## [2026.12.07.0020] - 2026-12-07

## Drops 6 more secret names when site data is copied

### Changed

- Drop six more secret names from the shared site file copy.

## [2026.12.05.0019] - 2026-12-05

## 7 changes: the site connection works with a site saved twice

### Changed

- Synchronize the shared SuiteCommon module.

### Fixed

- Connect when the ConfigMgr console saved one site twice.
- Refuse a connection to another site than the one asked for.
- Reconnect when the site drive names another server than the provider.
- Write the shared site file from one process at a time.
- Report a save that could not update the shared site file.
- Retry old site data after a conflict, and keep files already copied.

## [2026.12.01.0018] - 2026-12-01

## 2 fixes: Cancel stops Deploy between waves and the window stays open

### Fixed

- Stop Deploy before the next wave on Cancel and list the waves not created.
- Keep the window open while Deploy changes the site.

## [2026.11.23.0017] - 2026-11-23

## 1 change: send the plan to Deployment Helper with one button

### Added

- Send the plan to Deployment Helper with **Send Plan**. No file copy by hand.

## [2026.11.22.0016] - 2026-11-22

## 4 changes: per-site data, read-only site code, footer note, safer dry run

### Changed

- Keep the wave list, the action log and the reports per site under the data folder.
- Show the site code read-only in Options when the launcher chose the site.
- Show a footer note when the launcher chooses another site.

### Fixed

- Stop the window from failing on a dry run that plans no deployments.

## [2026.11.20.0015] - 2026-11-20

## 5 changes: one-query collection list, ConfigMgr wording, tooltips, safer capture tool

### Changed

- Use ConfigMgr terms in the window text and the guide.
- Define the terms wave and ring in the README and the guide.
- Add tooltips to buttons and fields.

### Fixed

- Read the collection list with one query, not one call per collection.
- Stop only the processes the capture tool started, not other PowerShell windows.

## [2026.11.18.0014] - 2026-11-18

## 15 changes: per-collection update status, notes, Cancel, 1080p layout

### Changed

- Compact density for a 1080p work area: 36 px sidebar, 26 px controls, 24 px rows.
- Open maximized on first start; the Deploy view shares its free height between both grids.
- Capture the maximized window; the capture reports a verdict and the images it produced.
- Retake the guide and README images at the 1080p work area, light state images added.

### Added

- Test the density and the vacant area of every view at the work area.
- List the guide images that no capture run produced.
- Show the hover and pressed look of each button in the guide.
- Add the test plan.
- Test the shell logic, the script calls and the start-up without the console (Shell.Logic, Script.Contract and Startup tests).

### Fixed

- Draw grid column headers in the case of their text (Title Case), not in capitals. A window test reads the drawn header text of every view in both themes.
- Guard the buttons of the vendored SuiteCommon dialogs: the check no longer skips them, and the vendored SuiteCommon gives its dialogs ThemedButtonStyle.
- Vendor SuiteCommon with the atomic settings save: the settings file is written to a temp file and replaced in one step, so a failed write cannot leave it truncated.
- Capture tool lock follows D-16: the lock text is owner|pid|start, a lock is stale only after 30 minutes with no running owner process, a live owner lock is never removed, a removed lock is reported, and the holder refreshes it.
- Build the plan with a retry of transient faults, a note for a slice that fails (the plan then says it is built from incomplete data), the update status read per target collection with a join on its members (the members are no longer read), and a Cancel button on the progress overlay.
- Start the app again: the Cancel button of the progress overlay is looked up at start, and a guard test checks that every button with a click handler is looked up.

## [2026.11.15.0013] - 2026-11-15

## 9 disabled controls now dim

### Changed

- Treat disabled controls as exempt from 4.5:1 text contrast and require them to look dimmed.
- Dim disabled text boxes, combo boxes and date pickers.

## [2026.11.15.0012] - 2026-11-15

## 44 guide images retaken with blue pressed buttons and the light inactive title bar

### Fixed

- Keep accent and neutral buttons blue or neutral when hovered or pressed, never black.
- Show the inactive light title bar in SuiteCommon blue with dark caption text.

### Added

- Judge button states and title bar text in both themes, for the main window and a dialog.
- Check the body of every dialog against the theme in the chrome window test.
- Guard that window tests open windows only inside try and finally.

### Changed

- Retake the 44 guide images, README images included, with the current buttons and title bar.
- Guard that every README image is a guide image that the capture tool produces.
- Close every window that a window test call leaves open.
- Sync the vendored SuiteCommon with the window body and cleanup helpers.
- Sync the vendored SuiteCommon with the inactive title bar and the button templates.
- Skip the text of disabled buttons in the contrast probe, because the templates dim them.

## [2026.11.14.0011] - 2026-11-14

## 44 guide images retaken with bordered dialog buttons

### Changed

- Retake the guide images with the shared dialog chrome borders.
- Sync the vendored SuiteCommon with the 1 px dialog button borders.

### Added

- Add window tests for the button states and the dialog chrome.

## [2026.11.14.0010] - 2026-11-14

## 44 guide images retaken with gray button borders

### Fixed

- Retake the guide images with 1 px gray button borders.

## [2026.11.14.0009] - 2026-11-14

## 1 px gray borders on every button in both themes

### Fixed

- Show button borders at 1 px in gray, not in the text color.
- Add guards for button styles, muted text brushes and the dialog theme call.
- Make the PowerShell sources and the files they read plain ASCII.
- Add the encoding guard.

## [2026.11.14.0008] - 2026-11-14

## 4.5:1 or more contrast on the inactive title bar in both themes

### Fixed

- Show the inactive title bar text at 4.5:1 contrast or more in both themes.
- Show text boxes, combo boxes and grid headers with the shared border and disabled-text styles.
- Let the window tests show their windows at 80,80 when SUITE_VISIBLE_WINDOWS is 1.
- Refresh the vendored SuiteCommon library to release 2026.11.13.0083.

## [2026.11.13.0007] - 2026-11-13

## 1 footer style for the status text and the site text

### Added

- Show the site code and the SMS Provider in the footer as one text, for example `Site ABC`, a middle dot, and `sms01.example.com`. The footer shows `Site not set` while a value is empty. Select the text to open Options.
- Add a guard test for the footer: one status element, no font setting on it, the footer calls, and no editable site field outside Options.

### Changed

- Replace the bold 14 pt site code and SMS Provider titles and the 12 pt site code in the footer with the one footer style of SuiteCommon. The status text no longer sets its own font size.
- Refresh the vendored SuiteCommon library to release 2026.11.13.0082.
- Retake the user guide images and the README screenshot.

### Fixed

- Show page headers, status and About text in the normal weight, not bold.
- Add a guard test that fails when text other than a field title is bold.
- Do nothing when you select the site text in the footer while an action runs. The Options button is off then, and so is the footer click.

## [2026.11.12.0006] - 2026-11-12

## 1 button style for every dialog and window

### Fixed

- Show white text on blue buttons in light mode.
- Keep text contrast when a button is hovered or pressed.
- Raise the dark theme button border to 3:1 contrast.
- Show field titles in bold 14 pt and field values in normal weight.
- Show no raw exception text in the window.

### Changed

- Use one themed style for every button and one secondary style for dialogs.
- Retake the user guide images.

### Added

- Add tests that guard button text and border contrast.

## [2026.11.10.0005] - 2026-11-10

## 44 user guide images retaken

### Fixed

- Show the app name, not Options, in the title of each Options message box.
- Meet 4.5:1 text and 3:1 border contrast on disabled buttons and tab headers.
- Meet 4.5:1 text and 3:1 border contrast in the light theme and the dark theme.
- Use the signed-in account for an SMS Provider on the same computer, not a credential.

### Added

- Add window tests for titles, centering, contrast and clipping. CI runs them.
- Add capture scripts in tools/guide-capture. One command retakes all guide images.

### Changed

- Correct the user guide against the code.
- Retake all 44 user guide images.

## [2026.11.07.0004] - 2026-11-07

## 1 user guide ships with the release

### Added

- Add the user guide (docs/index.md) with images of the running window.

## [2026.11.06.0003] - 2026-11-06

## 1 data access that uses the supported ConfigurationManager cmdlets

### Changed

- Read the site with the ConfigurationManager cmdlets (Get-CMSoftwareUpdate, Get-CMCollection, Get-CMCollectionMember, Get-CMMaintenanceWindow, Get-CMSoftwareUpdateDeployment, Get-CMSoftwareUpdateSyncStatus, Get-CMDeviceCollection, Get-CMFolder). The tool needs the Configuration Manager console on the computer.
- Read the update status of each device and the folder of each collection with Invoke-CMWmiQuery, because no cmdlet returns them.
- Create a software update group and a deployment of that group for each wave. The tool created one deployment without a group before.
- Require the site code in Options and in the command line script. The tool no longer asks the SMS Provider for it.
- Write the plan file as a Suite ring plan that Deployment Helper loads (docs/plan-format.md).

### Added

- Stop with a plain message at start when the console is not installed.
- Add ConvertFrom-UpdatePlanJson and Test-UpConsoleModule.

## [2026.11.06.0002] - 2026-11-06

## 5 defects fixed that the user guide found

### Fixed

- Show the full Plan subtitle when the window opens, not only after a change of view.
- Cut a long update title with an ellipsis in both grids and show the full title as a tooltip.
- Tab through Export JSON, Export Markdown and Export HTML in the order that the window shows them.
- Write "1 device" in the Markdown and HTML report for a collection of one device.
- Reset the Skipped updates tab header to "Skipped updates" when a change of the connection clears the plan.

## [2026.11.06.0001] - 2026-11-06

## 1 window app that plans update waves

### Added

- Open a window that plans software update rollouts in waves.
- Pick wave collections from a searchable folder tree.
- Set the start date, days between waves, days to deadline and lowest severity.
- Show the plan as a grid, a Markdown report and an HTML report.
- Export the plan as JSON, Markdown or HTML.
- Run a dry run of the deployment step with the WhatIf switch.
- Create the deployments after Enable actions is on and a confirmation.
- Block deployments to built-in collections.
- Write one action log record for each dry run and each deployment.
- Keep the command line script `Invoke-UpdatePlanner.ps1`.
