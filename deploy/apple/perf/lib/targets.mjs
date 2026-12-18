import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export const BUNDLE_ID = "com.capybaraharmony.cobalt";

export function execCapture(cmd, args, opts = {}) {
  try {
    const stdout = execFileSync(cmd, args, {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
      maxBuffer: 64 * 1024 * 1024,
      ...opts,
    });
    return { ok: true, code: 0, stdout, stderr: "" };
  } catch (err) {
    return {
      ok: false,
      code: typeof err.status === "number" ? err.status : 1,
      stdout: err.stdout?.toString?.("utf8") ?? "",
      stderr: err.stderr?.toString?.("utf8") ?? err.message ?? "",
    };
  }
}

export function which(tool) {
  const res = execCapture("which", [tool]);
  return res.ok ? res.stdout.trim() : null;
}

export function listSimRuntimes() {
  const res = execCapture("xcrun", ["simctl", "list", "-j", "runtimes"]);
  if (!res.ok) return [];
  try {
    const parsed = JSON.parse(res.stdout);
    return (parsed.runtimes ?? []).filter((r) => r.isAvailable);
  } catch {
    return [];
  }
}

export function listSimDevices() {
  const res = execCapture("xcrun", ["simctl", "list", "-j", "devices", "available"]);
  if (!res.ok) return [];
  try {
    const parsed = JSON.parse(res.stdout);
    const out = [];
    for (const [runtime, devices] of Object.entries(parsed.devices ?? {})) {
      const platform = runtime.includes("tvOS")
        ? "tvos"
        : runtime.includes("iOS")
          ? "ios"
          : runtime.includes("watchOS")
            ? "watchos"
            : runtime.includes("xrOS")
              ? "visionos"
              : "other";
      const osMatch = runtime.match(/SimRuntime\.[A-Za-z]+-([0-9]+-[0-9]+)/);
      const osVersion = osMatch ? osMatch[1].replace(/-/g, ".") : runtime;
      for (const dev of devices ?? []) {
        if (!dev.isAvailable) continue;
        out.push({
          kind: "sim",
          platform,
          runtime,
          osVersion,
          udid: dev.udid,
          name: dev.name,
          state: dev.state,
        });
      }
    }
    return out;
  } catch {
    return [];
  }
}

export function listPhysicalDevices() {
  const tmpFile = path.join(os.tmpdir(), `cobalt-devicectl-${process.pid}-${Date.now()}.json`);
  try {
    const res = execCapture("xcrun", ["devicectl", "list", "devices", "--json-output", tmpFile]);
    if (!res.ok || !fs.existsSync(tmpFile)) return [];
    const parsed = JSON.parse(fs.readFileSync(tmpFile, "utf8"));
    const devices = parsed?.result?.devices ?? [];
    return devices
      .filter((d) => {
        const hw = d?.hardwareProperties ?? {};
        const platform = (hw.platform ?? "").toLowerCase();
        const isPhysical = hw.reality === "physical";
        return isPhysical && (platform === "ios" || platform === "tvos" || platform === "ipados");
      })
      .map((d) => {
        const hw = d.hardwareProperties ?? {};
        const conn = d.connectionProperties ?? {};
        const devProps = d.deviceProperties ?? {};
        const rawPlat = (hw.platform ?? "").toLowerCase();
        const platform = rawPlat === "tvos" ? "tvos" : "ios";
        return {
          kind: "device",
          platform,
          coreDeviceId: d.identifier,
          udid: hw.udid ?? d.identifier,
          name: devProps.name ?? hw.marketingName ?? d.identifier,
          model: hw.marketingName ?? hw.productType ?? "unknown",
          osVersion: devProps.osVersionNumber ?? "unknown",
          state: conn.tunnelState ?? conn.pairingState ?? "unknown",
          available:
            conn.pairingState === "paired" &&
            (conn.tunnelState === "connected" ||
              conn.tunnelState === "available" ||
              conn.transportType === "wired" ||
              conn.transportType === "localNetwork"),
        };
      });
  } catch {
    return [];
  } finally {
    try {
      fs.unlinkSync(tmpFile);
    } catch {}
  }
}

export function ensureXcodeProject(repoRoot) {
  const appleDir = path.join(repoRoot, "apple");
  const projPath = path.join(appleDir, "Cobalt.xcodeproj");
  const specPath = path.join(appleDir, "project.yml");
  const pbxPath = path.join(projPath, "project.pbxproj");

  const needsGen =
    !fs.existsSync(pbxPath) ||
    (fs.existsSync(specPath) && fs.statSync(specPath).mtimeMs > fs.statSync(pbxPath).mtimeMs);

  if (needsGen) {
    const xg = which("xcodegen");
    if (!xg) {
      throw new Error("xcodegen is required to regenerate apple/Cobalt.xcodeproj (brew install xcodegen)");
    }
    const res = execCapture(xg, ["generate"], { cwd: appleDir });
    if (!res.ok) {
      throw new Error(`xcodegen generate failed:\n${res.stderr || res.stdout}`);
    }
  }
  return projPath;
}

export function resolveTarget({ platform, targetKind = "sim", deviceQuery = null }) {
  if (targetKind === "device") {
    const all = listPhysicalDevices().filter((d) => d.platform === platform);
    if (all.length === 0) {
      throw new Error(
        `No paired physical ${platform} devices found via devicectl.` +
          (platform === "tvos"
            ? " Pair your Apple TV in Xcode -> Window -> Devices and Simulators first."
            : " Connect or pair an iPhone/iPad in Xcode first.")
      );
    }
    if (deviceQuery) {
      const q = deviceQuery.toLowerCase();
      const matched = all.find(
        (d) =>
          d.udid.toLowerCase() === q ||
          d.coreDeviceId.toLowerCase() === q ||
          d.name.toLowerCase().includes(q)
      );
      if (!matched) {
        throw new Error(
          `No physical ${platform} device matching '${deviceQuery}'. Available: ${all.map((d) => `${d.name} (${d.udid})`).join(", ")}`
        );
      }
      return matched;
    }
    const preferred = all.find((d) => d.available) ?? all[0];
    return preferred;
  }

  // Simulator target
  const sims = listSimDevices().filter((d) => d.platform === platform);
  if (sims.length === 0) {
    if (platform === "tvos") {
      throw new Error(
        "No tvOS Simulator runtime is installed on this Mac.\n" +
          "Install it with: xcodebuild -downloadPlatform tvOS\n" +
          "Or run on a paired physical Apple TV with: --platform tvos --target device\n" +
          "You can also compile-verify CobaltTV without a simulator runtime via: deploy/apple/cobalt-perf doctor --check-build"
      );
    }
    throw new Error(`No available ${platform} simulators found (xcrun simctl list devices available).`);
  }

  if (deviceQuery) {
    const q = deviceQuery.toLowerCase();
    const matched = sims.find(
      (d) => d.udid.toLowerCase() === q || d.name.toLowerCase().includes(q)
    );
    if (!matched) {
      throw new Error(
        `No ${platform} simulator matching '${deviceQuery}'. Available: ${sims.map((d) => `${d.name} (${d.osVersion})`).join(", ")}`
      );
    }
    return matched;
  }

  // Prefer already-booted simulator, then flagship models.
  const booted = sims.find((d) => d.state === "Booted");
  if (booted) return booted;

  const preferredNames =
    platform === "tvos"
      ? ["Apple TV 4K (3rd generation)", "Apple TV 4K", "Apple TV"]
      : ["iPhone 17 Pro", "iPhone 18 Pro", "iPhone 16 Pro", "iPhone"];

  for (const name of preferredNames) {
    const match = sims.find((d) => d.name.includes(name));
    if (match) return match;
  }
  return sims[0];
}

export function buildApp({
  repoRoot,
  platform,
  target,
  configuration = "Release",
  derivedDataPath,
  logPath,
}) {
  const projectPath = ensureXcodeProject(repoRoot);
  const scheme = platform === "tvos" ? "CobaltTV" : "Cobalt";
  const sdk =
    platform === "tvos"
      ? target.kind === "sim"
        ? "appletvsimulator"
        : "appletvos"
      : target.kind === "sim"
        ? "iphonesimulator"
        : "iphoneos";

  const destination =
    target.kind === "sim"
      ? `platform=${platform === "tvos" ? "tvOS" : "iOS"} Simulator,id=${target.udid}`
      : `platform=${platform === "tvos" ? "tvOS" : "iOS"},id=${target.udid}`;

  const args = [
    "-project",
    projectPath,
    "-scheme",
    scheme,
    "-configuration",
    configuration,
    "-destination",
    destination,
    "-derivedDataPath",
    derivedDataPath,
    "build",
  ];
  if (target.kind === "sim") {
    args.splice(args.length - 1, 0, "CODE_SIGNING_ALLOWED=NO");
  }

  const res = execCapture("xcodebuild", args, { cwd: repoRoot });
  if (logPath) {
    fs.mkdirSync(path.dirname(logPath), { recursive: true });
    fs.writeFileSync(logPath, `${res.stdout}\n${res.stderr}`);
  }
  if (!res.ok) {
    const tail = (res.stderr || res.stdout).split("\n").slice(-40).join("\n");
    throw new Error(`xcodebuild failed for ${scheme} (${configuration}, ${sdk}):\n${tail}`);
  }

  const productDir = path.join(derivedDataPath, "Build", "Products", `${configuration}-${sdk}`);
  const appName = platform === "tvos" ? "CobaltTV.app" : "cobalt.app";
  let appPath = path.join(productDir, appName);
  if (!fs.existsSync(appPath) && fs.existsSync(productDir)) {
    const found = fs.readdirSync(productDir).find((f) => f.endsWith(".app"));
    if (found) appPath = path.join(productDir, found);
  }
  if (!fs.existsSync(appPath)) {
    throw new Error(`Build succeeded but no .app bundle found under ${productDir}`);
  }
  return { appPath, scheme, productDir };
}

export function findBuiltApp({ platform, targetKind, configuration = "Release", derivedDataPath }) {
  const sdk =
    platform === "tvos"
      ? targetKind === "sim"
        ? "appletvsimulator"
        : "appletvos"
      : targetKind === "sim"
        ? "iphonesimulator"
        : "iphoneos";
  const productDir = path.join(derivedDataPath, "Build", "Products", `${configuration}-${sdk}`);
  if (!fs.existsSync(productDir)) return null;
  const appName = platform === "tvos" ? "CobaltTV.app" : "cobalt.app";
  const direct = path.join(productDir, appName);
  if (fs.existsSync(direct)) return direct;
  const found = fs.readdirSync(productDir).find((f) => f.endsWith(".app"));
  return found ? path.join(productDir, found) : null;
}

function sleepMs(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

export function sanitizedStem(raw) {
  const cleaned = raw.replace(/[^a-zA-Z0-9._-]/g, "_").replace(/^\.+|\.+$/g, "");
  return cleaned || "perf-run";
}

function isSimAppRunning(udid, bundleId) {
  const res = execCapture("xcrun", ["simctl", "spawn", udid, "launchctl", "list"]);
  if (!res.ok) return false;
  const line = res.stdout.split("\n").find((l) => l.includes(`UIKitApplication:${bundleId}`));
  if (!line) return false;
  const pid = line.trim().split(/\s+/)[0];
  return pid && pid !== "-";
}

function readSimAppLogs(udid, processName) {
  const res = execCapture("xcrun", [
    "simctl",
    "spawn",
    udid,
    "log",
    "show",
    "--last",
    "2m",
    "--predicate",
    `process == "${processName}" OR subsystem == "com.capybaraharmony.cobalt"`,
  ]);
  if (!res.ok) return "";
  return res.stdout.split("\n").slice(-50).join("\n");
}

function startXctraceAttach({ template, udid, pid, traceOutPath, timeLimitSec }) {
  fs.mkdirSync(path.dirname(traceOutPath), { recursive: true });
  const args = [
    "xctrace",
    "record",
    "--template",
    template,
    "--device",
    udid,
    "--attach",
    String(pid),
    "--output",
    traceOutPath,
    "--no-prompt",
  ];
  if (timeLimitSec) {
    args.push("--time-limit", `${Math.ceil(timeLimitSec)}s`);
  }
  const child = spawn("xcrun", args, { stdio: ["ignore", "pipe", "pipe"] });
  let stderr = "";
  let stdout = "";
  child.stdout.on("data", (d) => (stdout += d.toString()));
  child.stderr.on("data", (d) => (stderr += d.toString()));
  return {
    child,
    stop: async () => {
      if (child.exitCode === null) {
        child.kill("SIGINT");
        await new Promise((resolve) => {
          const timer = setTimeout(() => {
            if (child.exitCode === null) child.kill("SIGKILL");
            resolve();
          }, 15_000);
          child.once("exit", () => {
            clearTimeout(timer);
            resolve();
          });
        });
      }
      return { code: child.exitCode, stdout, stderr };
    },
  };
}

export async function runPerfIteration({
  platform,
  target,
  appPath,
  suite,
  mode,
  scenario,
  duration,
  runID,
  timeoutSec = 120,
  traceTemplate = null,
  traceOutPath = null,
}) {
  const stem = sanitizedStem(runID);
  const launchArgs = [
    "-perfRun",
    runID,
    "-perfSuite",
    suite,
    "-perfMode",
    mode,
    "-perfScenario",
    scenario,
    "-perfDuration",
    String(duration),
    "-perfOutput",
    `${stem}.json`,
  ];

  if (target.kind === "sim") {
    execCapture("xcrun", ["simctl", "boot", target.udid]);
    execCapture("xcrun", ["simctl", "bootstatus", target.udid, "-b"]);
    execCapture("xcrun", ["simctl", "terminate", target.udid, BUNDLE_ID]);
    const inst = execCapture("xcrun", ["simctl", "install", target.udid, appPath]);
    if (!inst.ok) {
      throw new Error(`simctl install failed: ${inst.stderr || inst.stdout}`);
    }

    const containerRes = execCapture("xcrun", ["simctl", "get_app_container", target.udid, BUNDLE_ID, "data"]);
    if (!containerRes.ok) {
      throw new Error(`simctl get_app_container failed: ${containerRes.stderr || containerRes.stdout}`);
    }
    const dataDir = containerRes.stdout.trim();
    const perfDir = path.join(dataDir, "Library", "Caches", "perf");
    const reportPath = path.join(perfDir, `${stem}.json`);
    const donePath = path.join(perfDir, `${stem}.done`);
    try {
      fs.unlinkSync(reportPath);
    } catch {}
    try {
      fs.unlinkSync(donePath);
    } catch {}

    const launchRes = execCapture("xcrun", ["simctl", "launch", target.udid, BUNDLE_ID, ...launchArgs]);
    if (!launchRes.ok) {
      throw new Error(`simctl launch failed: ${launchRes.stderr || launchRes.stdout}`);
    }
    const pidMatch = launchRes.stdout.match(/:\s*(\d+)/);
    const launchedPid = pidMatch ? pidMatch[1] : null;

    let traceHandle = null;
    if (traceTemplate && traceOutPath && launchedPid) {
      traceHandle = startXctraceAttach({
        template: traceTemplate,
        udid: target.udid,
        pid: launchedPid,
        traceOutPath,
        timeLimitSec: timeoutSec,
      });
    }

    const deadline = Date.now() + timeoutSec * 1000;
    let crashedEarly = false;
    let sawAlive = false;
    const graceUntil = Date.now() + 8000;

    while (Date.now() < deadline) {
      if (fs.existsSync(donePath) && fs.existsSync(reportPath)) {
        break;
      }
      const running = isSimAppRunning(target.udid, BUNDLE_ID);
      if (running) {
        sawAlive = true;
      } else if (sawAlive && Date.now() > graceUntil) {
        // Give 1s in case the app exited right after writing the report.
        await sleepMs(1000);
        if (!fs.existsSync(donePath)) {
          crashedEarly = true;
          break;
        }
      }
      await sleepMs(400);
    }

    if (traceHandle) {
      await traceHandle.stop();
    }
    execCapture("xcrun", ["simctl", "terminate", target.udid, BUNDLE_ID]);

    if (!fs.existsSync(reportPath)) {
      const procName = platform === "tvos" ? "CobaltTV" : "cobalt";
      const logs = readSimAppLogs(target.udid, procName);
      throw new Error(
        (crashedEarly
          ? `App exited before writing perf report (${reportPath}).`
          : `Timed out after ${timeoutSec}s waiting for perf report (${donePath}).`) +
          (logs ? `\n--- recent app logs ---\n${logs}` : "")
      );
    }

    const report = JSON.parse(fs.readFileSync(reportPath, "utf8"));
    return { report, rawReportPath: reportPath, tracePath: traceTemplate ? traceOutPath : null };
  }

  // Physical device via devicectl
  const inst = execCapture("xcrun", ["devicectl", "device", "install", "app", "--device", target.coreDeviceId, appPath]);
  if (!inst.ok) {
    throw new Error(`devicectl install failed: ${inst.stderr || inst.stdout}`);
  }

  const launchJsonPath = path.join(os.tmpdir(), `cobalt-devlaunch-${process.pid}-${Date.now()}.json`);
  const launchRes = execCapture("xcrun", [
    "devicectl",
    "device",
    "process",
    "launch",
    "--device",
    target.coreDeviceId,
    "--terminate-existing",
    "--json-output",
    launchJsonPath,
    BUNDLE_ID,
    ...launchArgs,
  ]);
  if (!launchRes.ok) {
    try { fs.unlinkSync(launchJsonPath); } catch {}
    throw new Error(`devicectl launch failed: ${launchRes.stderr || launchRes.stdout}`);
  }
  let launchedPid = null;
  try {
    if (fs.existsSync(launchJsonPath)) {
      const parsed = JSON.parse(fs.readFileSync(launchJsonPath, "utf8"));
      launchedPid = parsed?.result?.process?.processIdentifier ?? null;
      fs.unlinkSync(launchJsonPath);
    }
  } catch {}

  let traceHandle = null;
  if (traceTemplate && traceOutPath && launchedPid) {
    traceHandle = startXctraceAttach({
      template: traceTemplate,
      udid: target.udid,
      pid: launchedPid,
      traceOutPath,
      timeLimitSec: timeoutSec,
    });
  }

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "cobalt-perf-dev-"));
  const localDone = path.join(tmpDir, `${stem}.done`);
  const localReport = path.join(tmpDir, `${stem}.json`);
  const deadline = Date.now() + timeoutSec * 1000;

  while (Date.now() < deadline) {
    const pullDone = execCapture("xcrun", [
      "devicectl",
      "device",
      "copy",
      "from",
      "--device",
      target.coreDeviceId,
      "--domain-type",
      "appDataContainer",
      "--domain-identifier",
      BUNDLE_ID,
      "--source",
      `Library/Caches/perf/${stem}.done`,
      "--destination",
      localDone,
    ]);
    if (pullDone.ok && fs.existsSync(localDone)) {
      break;
    }
    await sleepMs(1000);
  }

  if (traceHandle) {
    await traceHandle.stop();
  }

  const pullReport = execCapture("xcrun", [
    "devicectl",
    "device",
    "copy",
    "from",
    "--device",
    target.coreDeviceId,
    "--domain-type",
    "appDataContainer",
    "--domain-identifier",
    BUNDLE_ID,
    "--source",
    `Library/Caches/perf/${stem}.json`,
    "--destination",
    localReport,
  ]);
  if (!pullReport.ok || !fs.existsSync(localReport)) {
    throw new Error(`Timed out or failed pulling perf report from physical device ${target.name}.`);
  }

  const report = JSON.parse(fs.readFileSync(localReport, "utf8"));
  return { report, rawReportPath: localReport, tracePath: traceTemplate ? traceOutPath : null };
}

export function runDoctor(repoRoot) {
  const runtimes = listSimRuntimes();
  const sims = listSimDevices();
  const physical = listPhysicalDevices();
  const iosSims = sims.filter((s) => s.platform === "ios");
  const tvosSims = sims.filter((s) => s.platform === "tvos");
  const iosRuntimes = runtimes.filter((r) => (r.platform ?? r.identifier ?? "").toLowerCase().includes("ios"));
  const tvosRuntimes = runtimes.filter((r) => (r.platform ?? r.identifier ?? "").toLowerCase().includes("tvos"));
  const sdksRes = execCapture("xcodebuild", ["-showsdks"]);
  const hasTvOSSdk = sdksRes.ok && sdksRes.stdout.includes("appletvsimulator");
  const hasIOSSdk = sdksRes.ok && sdksRes.stdout.includes("iphonesimulator");

  return {
    tools: {
      xcodebuild: which("xcodebuild"),
      xcodegen: which("xcodegen"),
      xctrace: which("xctrace"),
      node: process.version,
    },
    project: {
      specExists: fs.existsSync(path.join(repoRoot, "apple", "project.yml")),
      xcodeprojExists: fs.existsSync(path.join(repoRoot, "apple", "Cobalt.xcodeproj", "project.pbxproj")),
    },
    sdks: {
      iosSimulator: hasIOSSdk,
      tvosSimulator: hasTvOSSdk,
    },
    runtimes: {
      ios: iosRuntimes.map((r) => `${r.name} (${r.version})`),
      tvos: tvosRuntimes.map((r) => `${r.name} (${r.version})`),
    },
    simulators: {
      iosCount: iosSims.length,
      iosBooted: iosSims.filter((s) => s.state === "Booted").map((s) => `${s.name} (${s.osVersion})`),
      tvosCount: tvosSims.length,
      tvosBooted: tvosSims.filter((s) => s.state === "Booted").map((s) => `${s.name} (${s.osVersion})`),
    },
    physicalDevices: physical,
    hints: [
      ...(tvosSims.length === 0
        ? [
            "tvOS Simulator runtime is not installed yet. Install with: xcodebuild -downloadPlatform tvOS",
            "Or pair a physical Apple TV in Xcode and run with: --platform tvos --target device",
          ]
        : []),
    ],
  };
}
