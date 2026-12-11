// Runs the Supabase CLI inside Docker. Windows Smart App Control blocks the unsigned supabase.exe,
// but Docker is allowed, so the Linux CLI runs in a container and drives the same local stack.
// Usage: node dev/supabase.mjs start | stop | status | db reset | migration new <name> ...
import { execFileSync, spawnSync } from "node:child_process";
import path from "node:path";

const IMAGE = "local/supabase-cli:3.4.0";
const root = path.resolve(import.meta.dirname, "..");  // repo root (holds supabase/)

// Docker Desktop sees C:\x\y as /run/desktop/mnt/host/c/x/y; using that path inside the container
// keeps the CLI's own bind mounts (templates, functions) pointing at real host folders.
const hostPath = root.replace(/^([A-Za-z]):/, (_, d) => `/run/desktop/mnt/host/${d.toLowerCase()}`).replaceAll("\\", "/");

const hasImage = spawnSync("docker", ["image", "inspect", IMAGE], { stdio: "ignore" }).status === 0;
if (!hasImage) {
  execFileSync("docker", ["build", "-t", IMAGE, "-f", path.join(root, "dev/supabase-cli.Dockerfile"), path.join(root, "dev")], { stdio: "inherit" });
}

const r = spawnSync(
  "docker",
  ["run", "--rm", "-i", "--network", "host", "-v", "//var/run/docker.sock:/var/run/docker.sock", "-v", `${root}:${hostPath}`, "-w", hostPath, IMAGE, ...process.argv.slice(2)],
  { stdio: "inherit", env: { ...process.env, MSYS_NO_PATHCONV: "1" } },
);
process.exit(r.status ?? 1);
