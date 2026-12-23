# libvaxis Windows input shutdown

`Loop.stop()` must return even when the Windows input reader is idle or blocked on
a full event queue. The pinned libvaxis revision handles this itself: it closes the
queue, signals a dedicated event that wakes the console wait, and cancels/joins the
reader. No local patch is applied.

Before the Zig 0.17 migration the project patched an older libvaxis revision,
because stopping could wait forever for another real console event. That patch
remains in Git history (`scripts/patches/vaxis-windows-stop.patch`).

## Regression

```powershell
zig build terminal-stop-probe -Doptimize=fast
dotnet run --project tests\predictor\PredictorRegressionTests.csproj -c Release -- --terminal-stop-check "$PWD\zig-out\bin\zigstory-input-stop-probe.exe"
```

The isolated ConPTY harness starts a real input reader, waits for it to become
idle, calls stop without any key input, and verifies return. A second case fills
the event queue before stopping. This also runs through `just performance` on
Windows. Rerun it whenever the libvaxis pin changes. These tests cover Windows
console I/O, not physical key latency or terminal display composition.