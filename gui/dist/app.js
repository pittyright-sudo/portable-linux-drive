const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;

const state = {
  mode: "full", // "full" | "fixOnly" | "testMode"
  drives: [],
  selectedDrive: null,
  selectedIso: null,
  checksumStatus: null,
  hostResources: null,
  latestUpdate: null,
  logLines: [],
  currentStep: 0,
};

const $ = (id) => document.getElementById(id);

function showToast(msg, type = "info", timeoutMs = 4500) {
  const el = $("toast");
  el.textContent = msg;
  el.className = "toast" + (type === "ok" ? " toast-ok" : type === "err" ? " toast-err" : "");
  clearTimeout(el._timer);
  if (timeoutMs > 0) {
    el._timer = setTimeout(() => el.classList.add("hidden"), timeoutMs);
  }
}

function showView(viewId) {
  for (const id of ["setupView", "progressView", "finishView"]) {
    $(id).classList.toggle("hidden", id !== viewId);
  }
}

function updateStartButtonState() {
  const btn = $("startBtn");
  if (state.mode === "testMode") {
    btn.disabled = !state.selectedIso;
    btn.textContent = "Start Safe Test Build";
  } else if (state.mode === "fixOnly") {
    btn.disabled = !state.selectedDrive;
    btn.textContent = "Run Phase 2 Fix Only";
  } else {
    btn.disabled = !(state.selectedDrive && state.selectedIso);
    btn.textContent = "Start Build";
  }
}

function renderDriveDropdown() {
  const sel = $("driveSelect");
  const showNonUsb = $("showNonUsbChk").checked;
  const filtered = state.drives.filter((d) => showNonUsb || d.isUsb);

  sel.innerHTML = "";
  if (filtered.length === 0) {
    const opt = document.createElement("option");
    opt.value = "";
    opt.textContent = state.drives.length === 0
      ? "No external drives detected — plug in a USB drive & click Refresh"
      : "No USB drives found (check 'Show non-USB secondary drives' below)";
    sel.appendChild(opt);
    state.selectedDrive = null;
    $("driveMeta").classList.add("hidden");
    updateStartButtonState();
    return;
  }

  for (const d of filtered) {
    const opt = document.createElement("option");
    opt.value = String(d.number);
    const prefix = d.isUsb ? (d.isRemovable ? "[USB Flash] " : "[USB SSD] ") : "[NOT USB!] ";
    opt.textContent = `${prefix}Disk ${d.number} — ${d.friendlyName} (${d.sizeGb} GB)`;
    sel.appendChild(opt);
  }

  const prev = state.selectedDrive && filtered.find((d) => d.number === state.selectedDrive.number);
  const chosen = prev || filtered[0];
  sel.value = String(chosen.number);
  onDriveSelected(chosen);
}

function onDriveSelected(drive) {
  state.selectedDrive = drive;
  const box = $("driveMeta");
  if (!drive) {
    box.classList.add("hidden");
    updateStartButtonState();
    return;
  }

  const tags = [];
  if (drive.isUsb && !drive.isRemovable) tags.push('<span class="badge badge-green">USB SSD</span>');
  if (drive.isUsb && drive.isRemovable) tags.push('<span class="badge badge-amber">USB Flash (Slower)</span>');
  if (!drive.isUsb) tags.push('<span class="badge badge-amber">NOT USB!</span>');
  if (drive.hasWindows) tags.push('<span class="badge badge-red">HAS WINDOWS!</span>');

  box.innerHTML = `
    <div class="tag-row">${tags.join("")}</div>
    <div><strong>Model:</strong> ${escapeHtml(drive.friendlyName)} (${drive.sizeGb} GB, ${escapeHtml(drive.busType)})</div>
    <div><strong>Serial:</strong> ${escapeHtml(drive.serialNumber)} &middot; <strong>Volumes:</strong> ${escapeHtml(drive.volumes)}</div>
  `;
  box.classList.remove("hidden");

  if (drive.isRemovable && !$("skipDriversChk").checked) {
    $("skipDriversChk").checked = true;
    showToast("USB flash drive detected — enabled 'Skip extra driver downloads' to prevent I/O errors.", "info", 5000);
  }
  updateStartButtonState();
}

function escapeHtml(str) {
  return String(str ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

async function refreshDrives() {
  $("refreshDrivesBtn").disabled = true;
  try {
    state.drives = await invoke("list_drives");
    renderDriveDropdown();
  } catch (e) {
    showToast(`Failed listing drives: ${e}`, "err");
  } finally {
    $("refreshDrivesBtn").disabled = false;
  }
}

async function loadHostResources() {
  try {
    const r = await invoke("get_host_resources");
    state.hostResources = r;
    $("hostPill").textContent = `${r.totalGb} GB RAM (${r.freeGb} GB free) · ${r.logicalCpus} threads`;
    $("resourceSummary").innerHTML = `
      <span><strong>Installer VM:</strong> ${r.vmRamMb} MB RAM, ${r.vmCpus} CPU(s), ${r.vmVramMb} MB VRAM</span>
      <span><strong>Phase 2 Alpine VM:</strong> ${r.fixRamMb} MB RAM, ${r.fixCpus} CPU(s)</span>
    `;
    if (r.lowRam) {
      showToast(`Low free RAM (${r.freeGb} GB free). Consider closing heavy apps or browser tabs.`, "err", 7000);
    }
    if (r.bitlockerOn) {
      $("bitlockerNote").textContent =
        "Note: BitLocker is ON for C:. Windows booting is unaffected; Linux simply cannot read C: without your recovery key.";
      $("bitlockerNote").classList.remove("hidden");
    }
  } catch (e) {
    $("hostPill").textContent = "Hardware auto-detect ready";
  }
}

async function handlePickIso() {
  try {
    const iso = await invoke("pick_iso_file");
    if (!iso) return;
    state.selectedIso = iso;
    $("isoEmpty").classList.add("hidden");
    $("isoSelected").classList.remove("hidden");
    $("isoName").textContent = `${iso.fileName} (${iso.sizeGb} GB)`;
    $("isoDetails").textContent = iso.path;
    updateStartButtonState();

    const pill = $("checksumPill");
    pill.className = "checksum-pill checksum-warn";
    pill.textContent = "Checking SHA256 checksum…";
    pill.classList.remove("hidden");

    const res = await invoke("verify_iso_checksum", { isoPath: iso.path });
    state.checksumStatus = res.status;
    if (res.status === "verified") {
      pill.className = "checksum-pill checksum-ok";
      pill.textContent = `✓ ${res.message}`;
    } else if (res.status === "mismatch") {
      pill.className = "checksum-pill checksum-err";
      pill.textContent = `✗ ${res.message}`;
    } else {
      pill.className = "checksum-pill checksum-warn";
      pill.textContent = res.message;
    }
  } catch (e) {
    showToast(`Failed selecting ISO: ${e}`, "err");
  }
}

function setMode(mode) {
  state.mode = mode;
  document.querySelectorAll(".mode-pill").forEach((el) => {
    el.classList.toggle("active", el.dataset.mode === mode);
  });
  $("realDriveArea").classList.toggle("hidden", mode === "testMode");
  $("testDriveArea").classList.toggle("hidden", mode !== "testMode");
  $("refreshDrivesBtn").classList.toggle("hidden", mode === "testMode");

  $("isoArea").classList.toggle("hidden", mode === "fixOnly");
  $("isoSkippedArea").classList.toggle("hidden", mode !== "fixOnly");
  $("browseIsoBtn").classList.toggle("hidden", mode === "fixOnly");

  updateStartButtonState();
}

function setTaskProgress(pct, label, indeterminate = true) {
  const clamped = Math.max(4, Math.min(100, Math.round(pct)));
  $("taskProgressFill").style.width = `${clamped}%`;
  $("taskProgressFill").classList.toggle("indeterminate", indeterminate && clamped < 100);
  $("taskProgressPct").textContent = `${clamped}%`;
  if (label) $("taskProgressLabel").textContent = label;
}

function appendLog(line, level = "info") {
  state.logLines.push(line);
  const el = $("logOutput");
  const span = document.createElement("div");
  span.className = `log-${level}`;
  span.textContent = line;
  el.appendChild(span);
  el.scrollTop = el.scrollHeight;

  // Update per-task progress bar smoothly from live log milestones
  const flashMatch = line.match(/Flashing USB:\s*(\d+)%/i);
  if (flashMatch) {
    const pct = Number(flashMatch[1]);
    setTaskProgress(pct, line.replace(/^\s*\[\.\.\]\s*/, "").trim(), true);
    return;
  }
  const apkMatch = line.match(/\((\s*\d+)\/(\d+)\)\s+Installing/i);
  if (apkMatch) {
    const cur = Number(apkMatch[1].trim());
    const tot = Number(apkMatch[2]);
    const pct = 15 + Math.round((cur / Math.max(1, tot)) * 35);
    setTaskProgress(pct, `Installing Alpine tools (${cur}/${tot})…`, true);
    return;
  }
  if (line.includes("Downloading alpine-standard")) {
    setTaskProgress(35, "Downloading Alpine rescue ISO (~380 MB)…", true);
  } else if (line.includes("Helper ISO")) {
    setTaskProgress(25, "Helper ISO ready", true);
  } else if (line.includes("Wiping Disk")) {
    setTaskProgress(65, "Wiping & preparing target drive…", true);
  } else if (line.includes("VM running")) {
    setTaskProgress(55, "Waiting for you to finish Linux install in VirtualBox…", true);
  } else if (line.includes("Installer VM closed")) {
    setTaskProgress(100, "Installer VM closed — starting Phase 2…", false);
  } else if (line.includes("Booting headless Alpine rescue OS") || line.includes("Still booting headless Alpine")) {
    setTaskProgress(10, "Booting headless Alpine rescue OS…", true);
  } else if (line.includes("Alpine rescue OS booted") || line.includes("PORTFIX_START")) {
    setTaskProgress(18, "Alpine booted — loading drivers & network…", true);
  } else if (line.includes("Bringing up network")) {
    setTaskProgress(24, "Bringing up rescue network…", true);
  } else if (line.includes("Installing Alpine helper tools")) {
    setTaskProgress(28, "Installing Alpine helper tools…", true);
  } else if (line.includes("Running portable-fix.sh")) {
    setTaskProgress(55, "Mounting drive & configuring portable boot…", true);
  } else if (line.includes("[1/3]")) {
    setTaskProgress(65, "Configuring hardware-independent initramfs…", true);
  } else if (line.includes("[2/3]")) {
    setTaskProgress(78, "Updating drivers & rebuilding initramfs…", true);
  } else if (line.includes("[3/3]")) {
    setTaskProgress(92, "Installing UEFI fallback bootloader…", true);
  } else if (line.includes("PORTFIX_DONE") || line.includes("Portability fix completed automatically")) {
    setTaskProgress(100, "Portability fix complete!", false);
  }
}

function updateStepper(activeStep, total, label) {
  state.currentStep = activeStep;
  $("stepBadge").textContent = `Step ${activeStep}/${total}`;
  $("progressTitle").textContent = label || "Building Portable Linux Drive…";
  document.querySelectorAll(".step-item").forEach((item) => {
    const s = Number(item.dataset.step);
    item.classList.remove("active", "done");
    if (s < activeStep) item.classList.add("done");
    else if (s === activeStep) item.classList.add("active");
  });

  // Reset per-task progress bar when a new step starts
  const stepDefaultLabels = {
    1: "Validating selected drive…",
    2: "Checking Linux ISO…",
    3: "Checking Windows virtualization…",
    4: "Checking VirtualBox…",
    5: "Preparing helper disc & drive…",
    6: state.mode === "fixOnly" ? "Skipping installer VM…" : "Launching VirtualBox installer VM…",
    7: "Booting headless Alpine rescue VM…",
    8: "Cleaning up & restoring drive…",
  };
  setTaskProgress(activeStep === 8 ? 85 : 15, stepDefaultLabels[activeStep] || label, true);

  const callout = $("phaseCallout");
  const vmGuide = $("vmGuideCard");
  if (activeStep === 6 && state.mode !== "fixOnly") {
    callout.classList.add("hidden");
    vmGuide.classList.remove("hidden");
  } else if (activeStep === 7) {
    vmGuide.classList.add("hidden");
    callout.innerHTML =
      "<strong>Automatic Headless Phase 2:</strong> Alpine Linux is making your drive bootable on any PC. No action needed — wait 1–2 minutes.";
    callout.classList.remove("hidden");
  } else {
    vmGuide.classList.add("hidden");
    callout.classList.add("hidden");
  }
}

async function beginBuild() {
  state.logLines = [];
  $("logOutput").innerHTML = "";
  document.querySelectorAll("#vmGuideCard input[type='checkbox']").forEach((c) => (c.checked = false));
  updateStepper(1, 8, "Starting build…");
  showView("progressView");

  const config = {
    mode: state.mode,
    diskNumber: state.mode === "testMode" ? null : state.selectedDrive?.number ?? null,
    isoPath: state.mode === "fixOnly" ? null : state.selectedIso?.path ?? null,
    skipDrivers: $("skipDriversChk").checked,
    testDiskSizeGb: state.mode === "testMode" ? Number($("testSizeInput").value) || 32 : null,
  };

  try {
    await invoke("start_build", { config });
  } catch (e) {
    appendLog(`ERROR: ${e}`, "err");
    showToast(`Failed to start build: ${e}`, "err");
  }
}

/* ==================== IN-APP UPDATER ==================== */
async function checkForUpdates(silent = false) {
  const btn = $("updateBtn");
  const txt = $("updateBtnText");
  if (!silent) {
    btn.disabled = true;
    txt.textContent = "Checking…";
  }
  try {
    const res = await invoke("check_for_update");
    state.latestUpdate = res;
    if (res.updateAvailable) {
      btn.classList.add("has-update");
      txt.textContent = "New Update!";
      btn.title = `Update available: ${res.tagName} (current: v${res.currentVersion}). Click to update!`;
      if (!silent) {
        showToast(`New release ${res.tagName} is available! Click 'New Update!' to install.`, "ok", 6000);
      }
    } else {
      btn.classList.remove("has-update");
      txt.textContent = "Check for updates";
      btn.title = `Up to date (v${res.currentVersion})`;
      if (!silent) {
        showToast(`You're on the latest version (v${res.currentVersion}).`, "ok", 4000);
      }
    }
  } catch (e) {
    btn.classList.remove("has-update");
    txt.textContent = "Check for updates";
    if (!silent) {
      showToast(`Update check failed: ${e}`, "err", 5000);
    }
  } finally {
    btn.disabled = false;
  }
}

async function handleUpdateButtonClick() {
  if (state.latestUpdate && state.latestUpdate.updateAvailable) {
    const btn = $("updateBtn");
    const txt = $("updateBtnText");
    btn.disabled = true;
    txt.textContent = "Updating…";
    showToast(`Downloading ${state.latestUpdate.tagName}…`, "info", 0);
    try {
      const msg = await invoke("install_update", {
        downloadUrl: state.latestUpdate.downloadUrl,
        assetName: state.latestUpdate.assetName,
        releaseUrl: state.latestUpdate.releaseUrl,
      });
      showToast(msg, "ok", 6000);
    } catch (e) {
      showToast(`Update failed: ${e}`, "err", 7000);
      btn.disabled = false;
      txt.textContent = "New Update!";
    }
  } else {
    await checkForUpdates(false);
  }
}

/* ==================== BOOTSTRAP ==================== */
async function init() {
  try {
    const info = await invoke("get_app_info");
    $("versionBadge").textContent = `v${info.version}`;
  } catch {}

  // Event listeners from Rust backend
  await listen("build-log", (ev) => appendLog(ev.payload.line, ev.payload.level));
  await listen("build-step", (ev) => updateStepper(ev.payload.step, ev.payload.total, ev.payload.label));
  await listen("build-done", (ev) => {
    const { success, exitCode } = ev.payload;
    const banner = $("finishBanner");
    if (success) {
      document.querySelectorAll(".step-item").forEach((i) => {
        i.classList.remove("active");
        i.classList.add("done");
      });
      banner.className = "finish-banner finish-ok";
      $("finishHeading").textContent =
        state.mode === "testMode"
          ? "Test Mode Complete! No Physical Drives Were Touched"
          : "All Done! Your Portable Linux Drive Is Ready";
      $("finishSub").textContent =
        state.mode === "testMode"
          ? "You can test-boot the virtual disk below or delete it."
          : "Plug it into any UEFI PC, tap the boot menu key at power-on, and select your USB drive.";
    } else {
      banner.className = "finish-banner finish-err";
      $("finishHeading").textContent = `Build Finished With Errors (Exit Code ${exitCode})`;
      $("finishSub").textContent = "Open the log folder to inspect run.log and portfix-serial.log.";
    }
    $("testFinishActions").classList.toggle("hidden", state.mode !== "testMode");
    showView("finishView");
  });

  // UI bindings
  document.querySelectorAll(".mode-pill").forEach((btn) =>
    btn.addEventListener("click", () => setMode(btn.dataset.mode))
  );
  $("refreshDrivesBtn").addEventListener("click", refreshDrives);
  $("showNonUsbChk").addEventListener("change", renderDriveDropdown);
  $("driveSelect").addEventListener("change", (e) => {
    const num = Number(e.target.value);
    onDriveSelected(state.drives.find((d) => d.number === num) || null);
  });
  $("browseIsoBtn").addEventListener("click", handlePickIso);
  $("isoDropzone").addEventListener("click", handlePickIso);
  $("updateBtn").addEventListener("click", handleUpdateButtonClick);

  // Start button -> ERASE modal for Full Build, immediate for FixOnly / TestMode
  $("startBtn").addEventListener("click", () => {
    if (state.mode === "full") {
      const d = state.selectedDrive;
      $("eraseSummary").innerHTML = `
        <div><strong>Drive:</strong> Disk ${d.number} — ${escapeHtml(d.friendlyName)} (${d.sizeGb} GB, ${escapeHtml(d.busType)})</div>
        <div><strong>Serial:</strong> ${escapeHtml(d.serialNumber)}</div>
        <div><strong>ISO:</strong> ${escapeHtml(state.selectedIso.fileName)} (${state.selectedIso.sizeGb} GB)</div>
      `;
      $("eraseInput").value = "";
      $("confirmEraseBtn").disabled = true;
      $("eraseModal").classList.remove("hidden");
      $("eraseInput").focus();
    } else {
      beginBuild();
    }
  });

  $("eraseInput").addEventListener("input", (e) => {
    $("confirmEraseBtn").disabled = e.target.value.trim() !== "ERASE";
  });
  $("cancelEraseBtn").addEventListener("click", () => $("eraseModal").classList.add("hidden"));
  $("confirmEraseBtn").addEventListener("click", () => {
    $("eraseModal").classList.add("hidden");
    beginBuild();
  });

  // Log & Finish controls
  $("copyLogBtn").addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(state.logLines.join("\n"));
      showToast("Log copied to clipboard.", "ok", 2500);
    } catch {}
  });
  $("openLogDirBtn").addEventListener("click", () => invoke("open_log_folder"));
  $("focusVboxBtn").addEventListener("click", async () => {
    try {
      const msg = await invoke("focus_vbox_window");
      showToast(msg, "ok", 2500);
    } catch (e) {
      showToast(`${e}`, "err", 4000);
    }
  });
  $("finishOpenLogBtn").addEventListener("click", () => invoke("open_log_folder"));
  $("backToSetupBtn").addEventListener("click", () => {
    showView("setupView");
    refreshDrives();
  });
  $("testBootBtn").addEventListener("click", async () => {
    try {
      const msg = await invoke("launch_test_boot_vm");
      showToast(msg, "ok", 5000);
    } catch (e) {
      showToast(`${e}`, "err", 6000);
    }
  });
  $("deleteVdiBtn").addEventListener("click", async () => {
    try {
      const msg = await invoke("delete_test_vdi");
      showToast(msg, "ok", 4000);
    } catch (e) {
      showToast(`${e}`, "err", 5000);
    }
  });

  // Initial data load + silent background update check
  await Promise.all([refreshDrives(), loadHostResources()]);
  checkForUpdates(true);
}

window.addEventListener("DOMContentLoaded", init);
