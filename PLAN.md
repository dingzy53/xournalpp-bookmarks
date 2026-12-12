# PLAN: Fix the freeze after "Export PDF…" (v0.3.2)

> Found on Fedora 44, KDE Plasma (Wayland), Xournal++ 1.3.8, GTK 3.24.52, plugin 0.3.1.
> The 0.3.x refactor plan this file replaces is in git history (`git show a44e675:PLAN.md`).
>
> **Status (2026-12-12):** approach A chosen and implemented (§5, §6). `lua tests/run.lua`: 68 passed. `scripts/selftest.sh`: 0 failures. The old code fails both (9 unit failures; the selftest hangs). Still open: the manual platform tests (§6.5), then the `0.3.2` tag.

## 1. Symptom

- **Bookmarks: Export PDF…** writes the PDF correctly and shows "Successfully exported PDF with bookmarks".
- After the message is dismissed, Xournal++ ignores all input. The only way out is to terminate it (SIGTERM, then emergency save).
- The log has no Lua error. It ends with `PDF file successfully created`, then `Force close requested with signal 15`.

## 2. Evidence

- **Export itself works.** In the failing session, the exported PDF was written with pdftk's xref trailer and the expected outline (2 entries). No `xopp_bookmarks_*` temp files were left behind. So pdftk, the move and the cleanup all finished before the freeze.
- **Not a blocked main loop.** gdb on a stuck test instance shows the main thread idle in `g_main_context_iteration`.
- **Reproduced** in a real Xournal++ 1.3.8 with a throwaway config. The real save dialog was driven through lgi (see Appendix):
  - Click **Save** in the chooser, then **OK** in the success message.
  - Afterwards the "Save File" chooser is **still visible, modal, and holds the GTK grab**.
  - The main window gets no input. Sending **Cancel** to the stuck chooser does nothing.
- **Control runs:**
  - With the success message suppressed, the chooser closes and no grab remains.
  - With the old `app.saveAs` dialog and the same success message, nothing is left behind (§4, option A).
- **Regression since 0.3.0.** Commit b486c92 ("use non-deprecated Xournal++ APIs") moved the export from `app.saveAs` to `app.fileDialogSave`.

## 3. Root cause

This is a Xournal++ 1.3.x bug. The plugin triggers it by opening a modal dialog inside the `app.fileDialogSave` callback.

1. `app.fileDialogSave` uses `xoj::SaveExportDialog` (`src/core/gui/dialog/XojSaveDlg.cpp`, tag v1.3.8; the `release-1.3` branch is unchanged).
2. On **Save**, `SaveExportDialog::close()` does three things:
   - disconnects its `response` handler;
   - calls `gtk_window_close()`;
   - calls the plugin callback **synchronously**.
3. In GTK 3, `gtk_window_close()` only queues the delete event in an idle (`gtkwindow.c:1360`, 3.24.52).
4. The callback `bookmarks_export_to` (`Bookmarks/main.lua:285`) runs the whole export. It ends with `show_msg` → `app.openDialog` (`Bookmarks/bm_doc.lua:211`), a **modal** `GtkMessageDialog`, which takes the top of the grab stack.
5. When the idle runs, GTK drops `GDK_DELETE` for any window that is not at the top of the grab stack (`gtkmain.c:1825`). So the chooser is never destroyed.
6. After OK, the orphaned chooser is the top grab:
   - it is modal, so the main window ignores input;
   - its `response` handler is gone, so Save, Cancel and Esc do nothing;
   - it may sit behind other windows, so Xournal++ looks frozen.

Upstream's comment in `close()` expects exactly this case ("if the callback pops up another dialog, the first one won't close"), but the ordering does not prevent it under GTK 3. Upstream `master` (cbb991f) rewrote the dialog as a `GtkFileChooserNative` that is deleted after the callback, so later releases should not have the bug. 1.3.8 is the current release, so the plugin must work around it.

**Affected:** every `show_msg` reached from `bookmarks_export_to`:
- success, `main.lua:339`;
- errors, `main.lua:295`, `302` and `337`.

**Not affected:**
- Cancel shows nothing.
- Zenity prompts inside the callback (the existing-outline choice) are separate processes and take no GTK grab.
- Import, Manage and New never use `app.fileDialogSave`.

## 4. Decisions needed

1. **Fix approach.** Decided: **A** (owner, 2026-12-12).
   - **A. Go back to `app.saveAs` when it exists; keep `app.fileDialogSave` only as a fallback.**
     - Tested on 1.3.8: Save, export, success message, OK. Afterwards no chooser is visible and there is no grab.
     - `saveAs` runs `gtk_native_dialog_run`. The call is synchronous, but a nested main loop keeps Xournal++ responsive while the user browses. Windows and macOS get native dialogs.
     - No new dependency. It is a partial revert of b486c92.
     - Downside: deprecated ("Todo(gtk4) remove"). It is still present on `master`. Feature-detect it, and fall back to `fileDialogSave` where it is gone; any such build already has upstream's fixed dialog.
     - Checked: `saveAs` puts the whole suggested path into the name field. Accepting it saves into that folder (tested with a space and `ü` in the path).
   - **B. Use zenity's save dialog** (`zenity --file-selection --save`).
     - The export becomes one synchronous function.
     - Export would then need zenity as well as pdftk.
     - Trade-off: `io.popen` blocks the main loop for the whole time the user browses. On KDE that can bring up "not responding", the same prompt that ended in Terminate here.
   - **C. Keep `fileDialogSave` and never open `app.openDialog` inside its callback.** Report through zenity (`ui.info` / `ui.error`) instead. The frozen chooser stays on screen until the zenity box closes, and without zenity no error is shown at all. Rejected.
   - **D. Defer the message with lgi (`GLib.idle_add`).** Rejected: this fork exists to drop lgi, which is missing on Windows, macOS and Flatpak.
2. **Report upstream?** Optional issue on xournalpp/xournalpp for `release-1.3`. It is public, so the owner decides. The fix does not depend on it.
3. **Release:** patch release `0.3.2`.

## 5. Implementation (approach A)

1. **`Bookmarks/bm_doc.lua`:** `M.save_dialog(suggested, on_path, global_callback)`.
   - If `app.saveAs` exists: `on_path(app.saveAs(suggested) or "")`.
   - Otherwise: `app.fileDialogSave(global_callback, suggested)`.
   - Comment on `M.message`: never call it from inside an `app.fileDialogSave` callback on 1.3.x, with the reason.
2. **`Bookmarks/main.lua`:**
   - Move the body of `bookmarks_export_to` into a local `export_to(path)`.
   - `export_with_bookmarks()`: `need("pdftk")`, build the default path, then `local path = doc.ask_save_path(default)`. If a path came back, call `export_to(path)` directly. All messages are then shown after the chooser has closed.
   - Fallback when `app.saveAs` is missing: keep the global `bookmarks_export_to` as the `app.fileDialogSave` callback, which calls `export_to`. Builds without `saveAs` already have upstream's fixed dialog, so messages are safe there.
3. **README:** the Limitations line about macOS's Save dialog staying open was this same bug. It is replaced by a line on why Export uses `app.saveAs` and that the name field shows the whole path.
4. **`Bookmarks/plugin.ini`:** `version=0.3.2`.

## 6. Tests

1. **`tests/fake_app.lua`:**
   - Add `app.saveAs(name)`, which returns `s.saveAsResult` synchronously.
   - Model the 1.3.x bug: while a `fileDialogSave` callback runs, set a flag, and make `app.openDialog` raise an error if the flag is set.
   - Add an option to remove `app.saveAs`, for the fallback path.
2. **`tests/test_export.lua`:**
   - The success path and each error path show exactly one message, and none from inside a `fileDialogSave` callback.
   - Cancel (`nil` and `""`): nothing exported and no message.
   - `app.saveAs` is preferred when present. Without it, `app.fileDialogSave` is used and `bookmarks_export_to` still works (update the existing `async_save` case).
   - The default path passed to the dialog is unchanged: `<xopp stem>_export.pdf`, else `<pdf stem>_annotated.pdf`.
3. **`tests/selftest` (real Xournal++, lgi already required there):** add the export case from the Appendix.
   - Answer the chooser and the message dialog through lgi.
   - Assert: the PDF exists with the expected outline, no `GtkFileChooserDialog` is visible, and `Gtk.grab_get_current()` is nil.
   - This guards against the regression in a real app.
4. **Run:** `luac5.4 -p Bookmarks/*.lua tests/*.lua`, `lua5.4 tests/run.lua`, `scripts/selftest.sh`.
5. **Manual test on every platform**, because the save dialog changes on all of them: Linux KDE Wayland, Linux GNOME, Flatpak (check where the chosen path ends up), macOS and Windows. On each one: export, overwrite an existing file, cancel, and an error case (for example a read-only folder).

## 7. Release

One commit per step (code, tests, README, version). Tag `0.3.2` as in the repo standards. Push only when asked.

## Appendix: reproduction harness

A throwaway plugin in its own `XDG_CONFIG_HOME`, next to a symlink to `Bookmarks/`. Its `initUi` schedules these steps with lgi `GLib.timeout_add`:

1. `app.openFile(<copy>.xopp)`, add 2 bookmarks with `bm_doc.add_bookmark`, then `app.activateAction("save")` (so quitting does not prompt).
2. `loadfile(Bookmarks/main.lua)()`, then `export_with_bookmarks()`.
3. Find the visible `Gtk.FileChooserDialog` in `Gtk.Window.list_toplevels()`. Call `set_current_name("exported.pdf")` and `response(Gtk.ResponseType.OK)`.
4. Find the `Gtk.MessageDialog` and call `response(1)` (OK).
5. Log the visible toplevels and `Gtk.grab_get_current()`. Send `response(CANCEL)` to any chooser still open, then log again.

Results on 1.3.8:
- `fileDialogSave` (0.3.1): after step 4 and after the Cancel, `FileChooserDialog(visible=true modal=true)` remains and the grab is `Gtk.FileChooserDialog`.
- `fileDialogSave` with `bm_doc.message` stubbed out: no chooser and no grab.
- `app.saveAs`, answered from a timeout inside its nested loop, followed by `bookmarks_export_to(path)` and OK: no chooser, and the grab is nil.

Tips:
- Target the test instance's PID (`pgrep -P <timeout pid>`), never a bare `pgrep -x xournalpp`, which also matches any running Xournal++.
- Run gdb with `DEBUGINFOD_URLS=` so it does not stall downloading debuginfo.
