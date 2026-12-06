# Performance results

**No results yet.** This page fills in once the benchmark runs on a real Ampere A1 VM.

## Method

Same VM, same map (`de_dust2`), same bot counts, one setup at a time:

| Label | Setup |
|---|---|
| `baseline-community` | existing community Docker image (box86 + 32-bit srcds) |
| `ours-default` | srcds-arm, 64-bit srcds, box64 default settings (`--box64 default`) |
| `ours-tuned` | srcds-arm, 64-bit srcds, `box64/srcds.box64rc` (`--box64 tuned`) |

For each setup:

```bash
sudo bench/run.sh --name css --label ours-tuned --bots 0,16,31 --duration 600 --boot-runs 3
python3 bench/report.py bench/results/*.csv
```

For the Docker baseline, `bench/bench.py` is pointed at the container process with
`--process-name srcds_linux`.

A tuning value is kept only if it beats `ours-default` on server FPS or CPU without crashes in a
30-minute soak at 31 bots.
