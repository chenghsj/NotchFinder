# UI testing

Launch temporary UI test copies with `./script/build_and_run.sh --test` so the test session owns the app's lifetime. Pass automated checks after `--`, or finish an interactive session by pressing Enter. For a launch check, use `./script/build_and_run.sh --verify`.

Checks can drive and inspect the test copy with `"$NOTCH_FINDER_TEST_APP_BUNDLE/Contents/MacOS/NotchFinder" agent`. Run `agent help` for the commands. Set `NOTCH_FINDER_TEST_ISOLATE_TRASH=1` when a check moves items to the Trash.
