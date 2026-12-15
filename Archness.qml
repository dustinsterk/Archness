import QtQuick 2.7
import FileIO 1.0

Item {
    id: root
    width: 800; height: 480

    // ---- data interface (real rpmtest field names, dot-notation) ----------
    property var d: (typeof rpmtest !== 'undefined') ? rpmtest : null
    property real rpm:       demoOn ? demoRpm : (d ? d.rpmdata : 0)
    property real speed:     demoOn ? demoSpeed : (d ? d.speeddata : 0)      // km/h
    property real peakRpm:   0      // session high-water marks (PEAK card); in-memory,
    property real peakSpeed: 0      // km/h canonical -> reset on power cycle
    property real peakOilTemp:     -1e9   // session max, C canonical
    property real peakCoolant:     -1e9   // session max, C canonical
    property real peakOilPressMax: -1e9   // session max, PSI canonical
    property real peakOilPressMin:  1e9   // session min, PSI canonical (low oil press = danger)
    property real peakAfrMax:      -1e9   // session max, AFR canonical (leanest)
    property real peakAfrMin:       1e9   // session min, AFR canonical (richest)
    onSpeedChanged:     if (!demoOn && speed > peakSpeed)   peakSpeed   = speed
    onOiltempChanged:   if (!demoOn && oiltemp > peakOilTemp) peakOilTemp = oiltemp
    onWatertempChanged: if (watertemp > peakCoolant) peakCoolant = watertemp
    onAfrChanged:       { if (afr > peakAfrMax) peakAfrMax = afr;
                          if (afr < peakAfrMin) peakAfrMin = afr; }
    function resetPeaks() {
        peakRpm = 0; peakSpeed = 0;
        peakOilTemp = -1e9; peakCoolant = -1e9;
        peakOilPressMax = -1e9; peakOilPressMin = 1e9;
        peakAfrMax = -1e9; peakAfrMin = 1e9;
        peakGAcc = 0; peakGBrk = 0; accLast = 0; accBest = 0; maxPrev = 0;
        settingsRev += 1;
    }
    property int  gearpos:   demoOn ? demoGear : (d ? d.geardata : 0)
    property real watertemp: d ? d.watertempdata    : 0      // °C
    property real fuel:      d ? d.fueldata         : 0      // 0..100 %
    // ODO / TRIP raw values, tenths of a km as the host sends them. Plain bindings, as in
    // GTDash (confirmed to update correctly there, on DDU and on LFA without a poll).
    // Number(): the host value must be coerced, as GTDash's "/ 10" and RaceX's Number() both
    // do. Handing it straight to a real property leaves the property at 0 when the host
    // sends it as text (the assignment fails), which showed as "ODO 0" on the unit.
    property real odoRaw:  d ? (Number(d.odometer0data)    || 0) : 0
    property real tripRaw: d ? (Number(d.tripmileage0data) || 0) : 0
    property int  inputs:    d ? d.inputsdata       : 0
    // ECU ASCII status text over CAN (e.g. "TPMS Fault", "Slip %"). Host may send
    // it as a string or a NUL-terminated byte array; decode both. The raw read is
    // a binding so it stays reactive; absent in the sim -> "" (line stays hidden).
    // Read as a QML string so the host QByteArray/QString is coerced cleanly (the
    // reference dash does the same). Then sanitize: keep printable ASCII up to the
    // first NUL and trim. This drops the stray control/padding bytes that render as
    // boxes ("[]") while a multi-frame ECU message is still streaming in.
    // ECU ASCII status text (CAN canasciidata), shown raw. Read as a QML string
    // so the host value is coerced cleanly, then drop control / non-printable
    // bytes (which would render as boxes) and trim the ends — without truncating
    // at NULs. No buffering, assembly or rate-limiting: the line always reflects
    // exactly the current value the ECU is sending, and clears when it clears.
    property string canAsciiRaw: d ? d.canasciidata : ""
    readonly property string canAsciiStr: {
        var src = root.canAsciiRaw;
        if (!src) return "";
        var out = "";
        for (var i = 0; i < src.length; i++) {
            var c = src.charCodeAt(i);
            if (c >= 32 && c < 127) out += src.charAt(i);   // keep printable ASCII; drop NUL/control/high bytes
        }
        return root.canAsciiCollapse(out.trim());
    }
    // True if b is the same characters as a in a rotated order once spaces are
    // removed (b is a rotation of a). Recognizes a no-separator repeat that the
    // collapse reordered ("7% Slip" vs "Slip7%", "LTC Off" vs "OffLTC") so the
    // display can hold the version already shown instead of flipping to the garble.
    function canAsciiSameRotation(a, b) {
        // a = fresh candidate, b = the text already on screen. Only treat a as
        // a garbled rotation of b when a has NO separator but b DOES -- i.e. a
        // is the space-stripped, reordered repeat ("Slip7%" of "7% Slip"). Two
        // distinct single words that happen to be rotations (STOP/POST) both
        // lack spaces and so are left alone (hardened residual-risk guard).
        if (a.indexOf(" ") >= 0 || b.indexOf(" ") < 0) return false;
        var x = a.split(" ").join(""), y = b.split(" ").join("");
        if (!x.length || x.length !== y.length || x === y) return false;
        return (x + x).indexOf(y) >= 0;
    }
    // Message severity: faults outrank info. Drives BOTH the min-dwell and the
    // severity-hold gate in canAsciiSettle (one notion, no separate priority).
    function canAsciiSeverity(s) {
        if (!s) return 0;                                   // blank
        return (s.indexOf("FAULT") >= 0 || s === "TPMS") ? 2 : 1;   // 2 = fault-class, 1 = info
    }
    // Collapse a host buffer that does not self-clear and piles a message up.
    // Word-level only: drop word-fragments left by a window that opened or closed
    // mid-word, drop consecutive duplicate words, then collapse an exact repeated
    // phrase to one copy. Distinct messages ("TPMS FAULT", "Boost Control Fault
    // Detected") have no such repeat and pass through untouched.
    // NOTE: a char-level "smallest period" collapse was tried and removed -- it
    // mangled FAULT. Do NOT reintroduce it.
    function canAsciiCollapse(out) {
        if (!out.length) return "";
        var w = out.split(/\s+/);
        // The host window can open or close mid-word, so the first token may be a
        // SUFFIX of the real word ("AULT FAULT", "T FAULT", "ULT FAULT") and the
        // last token a PREFIX of it ("FAULT FAU", "LT FAULT FAU"). Drop those
        // partials. (substring, not endsWith/startsWith, for Qt 5.12.8 V4 safety.)
        if (w.length >= 2) {
            var f = w[0], s = w[1];
            if (f.length < s.length && s.substring(s.length - f.length) === f) w.shift();
        }
        if (w.length >= 2) {
            var e = w[w.length - 1], q = w[w.length - 2];
            if (e.length < q.length && q.substring(0, e.length) === e) w.pop();
        }
        var c = [];                                                // collapse consecutive duplicate words
        for (var a = 0; a < w.length; a++)
            if (a === 0 || w[a] !== w[a - 1]) c.push(w[a]);
        var n = c.length;                                          // collapse an exact repeated phrase
        for (var pp = 1; pp <= (n >> 1); pp++) {
            if (n % pp !== 0) continue;
            var rep = true;
            for (var j = pp; j < n; j++) { if (c[j] !== c[j - pp]) { rep = false; break; } }
            if (rep) return c.slice(0, pp).join(" ");
        }
        return c.join(" ");
    }
    property real oiltemp:   (demoOn && demoKey === "fxCold") ? demoOilT : (d ? d.oiltempdata : 0)      // °C (native)
    property real oilpress:  demoOn ? 58 : (d ? (d.oilpressuredata * 14.5038) : 0)  // native BAR -> PSI (canonical)
    // Smoothed oil-pressure display: sweeps up from 0 as the engine builds
    // pressure on start (and eases down on shut-off) instead of snapping.
    property real oilPressShown: 0
    Behavior on oilPressShown { SmoothedAnimation { velocity: 60 } }   // ~PSI/sec
    onOilpressChanged: { oilPressShown = oilpress;
                         if (demoOn) return;
                         if (oilpress > peakOilPressMax) peakOilPressMax = oilpress;
                         if (oilpress < peakOilPressMin) peakOilPressMin = oilpress; }
    property real afr:       d ? (d.o2data * 14.7)  : 0      // native lambda -> AFR (canonical, x14.7)
    property real battery:   d ? d.batteryvoltagedata : 0    // volts
    property real batteryShown: 0   // debounced volts actually shown (see battery throttle timer)

    // =======================================================================
    //  SETTABLE CONFIG  (the menu writes these directly; persisted to disk)
    // =======================================================================
    // --- engine / tach ---
    property int  rpmredline: 8000     // SHIFT RPM  (the red blocks and red numbers start here)
    readonly property int rpmmax: 9000  // full-scale rpm: fixed, it is painted on the face (1 .. 9)
    property int  rpmDamp:    3        // RPM DAMPING (1 = snappy ... 10 = smooth)

    // --- shift point per gear: 0 = use SHIFT RPM. When set, the shift lights,
    //     the red shift flash, the edge strobe and the gear-shield pulse use the
    //     current gear's value, and a marker on the rev bar shows where it is.
    //     The rev-bar color zones, cold rev limit and launch band do not move.
    property int  shiftG1: 0
    property int  shiftG2: 0
    property int  shiftG3: 0
    property int  shiftG4: 0
    property int  shiftG5: 0
    property int  shiftG6: 0
    readonly property bool shiftByGear: shiftG1 > 0 || shiftG2 > 0 || shiftG3 > 0 || shiftG4 > 0 || shiftG5 > 0 || shiftG6 > 0
    function shiftFor(g) {
        var a = [shiftG1, shiftG2, shiftG3, shiftG4, shiftG5, shiftG6];
        var v = (g >= 1 && g <= 6) ? a[g - 1] : 0;
        return v > 0 ? Math.min(v, rpmmax) : rpmredline;
    }
    // The gear is calculated by the OS and can read N / a wrong gear for a moment
    // mid-shift, so it has to hold for 200 ms before the shift point follows it.
    // Neutral and reverse use SHIFT RPM.
    property int  shiftGear: 0
    Timer { id: shiftGearTimer; interval: 200; repeat: false
            onTriggered: root.shiftGear = ((root.inputs & 0x4000000) !== 0) ? 0 : root.gearpos }
    onGearposChanged: shiftGearTimer.restart()
    readonly property int shiftNow: shiftFor(shiftGear)
    property real shiftMark: shiftNow            // marker position; slides when the gear changes
    Behavior on shiftMark { NumberAnimation { duration: 260; easing.type: Easing.OutCubic } }

    // --- rev bar colors: WHITE = white blocks, red at SHIFT RPM. ZONES = white below
    //     GREEN FROM, then green, yellow from YELLOW FROM, red from RED FROM.
    //     BLEND = green fading into white, red at SHIFT RPM.
    property int  barColors: 0        // 0 = WHITE, 1 = ZONES, 2 = BLEND
    property int  greenFrom:  0        // rpm
    property int  yellowFrom: 6000     // rpm
    property int  redFrom:    8000     // rpm
    // rpm where the bar (and its scale numbers) turn red
    readonly property int revRedStart: barColors === 1 ? redFrom : rpmredline

    // --- race animations (each has an FX: row in the menu; all event-driven) ---
    property bool fxSeq:      true     // sequential LED shift lights (replace the three rings)
    property bool fxEdge:     true     // screen-edge strobe at the shift point
    property bool fxRoll:     true     // gear number slides in from the side on a shift (off = pop)
    property bool fxBloom:    true     // glow widens in the red zone
    property bool fxLimiter:  true     // last segments stutter at RPM LIMIT
    property bool fxLaunch:   false     // launch target band when stationary with revs up
    property bool fxAccel:    true     // accel / brake bar under the big readout
    property bool fxStreaks:  true     // speed streaks in the wings
    property bool fxBest:     false     // MAX readout flashes + counts up on a new best
    property bool fxRace:     false     // RACE input: gauges shrink, gear + bar grow
    property bool fxBanner:   true     // critical warning banner across the center
    property bool fxCold:     false     // blue cold-oil rev ceiling on the bar
    property bool fxShutdown: true     // gauges slide out and back when the engine stops
    readonly property var fxKeys: ["fxSeq","fxEdge","fxRoll","fxBloom","fxLimiter","fxLaunch",
                                   "fxAccel","fxStreaks","fxBest","fxRace","fxBanner","fxCold","fxShutdown"]
    property int  launchRpm:  4000     // LAUNCH RPM: center of the launch target band (+/-300)

    // --- RIGHT WING: what the slot right of the gear shows ---
    //     0 = 0-100 km/h (0-60 mph) timer, 1 = fuel %, 2 = max speed, 3 = max rpm,
    //     4 = session timer, 5 = peak g, 6 = logo image (assets/wing_logo.png), 7 = off
    property int  rightWing: 6         // default: LOGO
    // LOGO TINT: recolor the logo image so single-color artwork stays visible on the
    // black shelf. 0 = OFF (image as supplied), 1 = WHITE, 2 = ACCENT. Uses the
    // image's transparency only.
    property int  logoTint: 2          // default: ACCENT
    // LOGO FILE: which image the LOGO option shows. "" = assets/wing_logo.png;
    // otherwise NAME selects assets/wing_logo_NAME.png. The choices are found by
    // listing the assets folder (LogoList.qml, loaded only while LOGO is selected).
    property string wingLogoName: ""
    property bool   wingLogoMissing: false          // chosen file failed to load -> show the default
    onWingLogoNameChanged: wingLogoMissing = false
    readonly property string wingLogoFile: "assets/wing_logo" + ((wingLogoName !== "" && !wingLogoMissing) ? "_" + wingLogoName : "") + ".png"
    Loader {
        id: logoLister
        active: root.rightWing === 6
        source: "LogoList.qml"
        onLoaded: item.folder = Qt.resolvedUrl("assets")
        onStatusChanged: if (status === Loader.Error) console.log("Archness: logo list unavailable (Qt.labs.folderlistmodel missing?)")
    }
    readonly property var wingLogos: (logoLister.status === Loader.Ready && logoLister.item) ? logoLister.item.names : []
    readonly property var rightWingNames: ["0-60 TIMER", "FUEL %", "MAX SPEED", "MAX RPM", "SESSION", "PEAK G", "LOGO", "OFF"]

    // 0-100 km/h (0-60 mph when SPEED UNIT is MPH) timer. Arms at a standstill,
    // starts when the car moves, stops at the target speed; the last time stays
    // up until the next run. Polled (50 ms) so it works without change signals.
    readonly property real accTarget: speedunits === 0 ? 100 : 60 * 1.609     // km/h
    property int  accState: 0          // 0 = waiting for a standstill, 1 = armed, 2 = running, 3 = done
    property real accT0:   0           // ms timestamp of the start
    property real accNow:  0           // running time, s (tenths)
    property real accLast: 0           // last completed run, s
    property real accBest: 0           // best run this session, s
    Timer {
        interval: 50; repeat: true; running: root.rightWing === 0 && !root.selfTest && !root.demoOn
        onTriggered: {
            var sp = root.speed, now = Date.now();
            if (root.accState === 2) {
                var e = (now - root.accT0) / 1000;
                if (sp >= root.accTarget) {
                    root.accLast = e; root.accState = 3;
                    if (root.accBest <= 0 || e < root.accBest) { root.accBest = e; if (root.fxBest) bestAnim.restart(); }
                } else if (sp < 1)  root.accState = 1;          // stopped again: re-arm
                else if (e > 60)    root.accState = 0;          // not a timed run
                else { var t = Math.floor(e * 10) / 10; if (t !== root.accNow) root.accNow = t; }
            } else if (sp < 1) { if (root.accState !== 1) root.accState = 1; }
            else if (root.accState === 1) { root.accT0 = now; root.accNow = 0; root.accState = 2; }
        }
    }

    // session timer: engine-running time since power-on
    property int sessionSec: 0
    Timer { interval: 1000; repeat: true; running: !root.engineOff && !root.selfTest && !root.demoOn; onTriggered: root.sessionSec += 1 }
    function fmtSession(t) {
        var m = Math.floor(t / 60), sec = t % 60;
        if (m < 100) return m + ":" + (sec < 10 ? "0" : "") + sec;                 // m:ss
        return Math.floor(m / 60) + "h" + (m % 60 < 10 ? "0" : "") + (m % 60);      // 1h45
    }

    // peak g: hardest acceleration / braking this session (from the accel bar's g)
    property real peakGAcc: 0
    property real peakGBrk: 0
    onAccelGChanged: { if (demoOn) return; if (accelG > peakGAcc) peakGAcc = accelG; if (-accelG > peakGBrk) peakGBrk = -accelG; }

    // --- color scheme: the accent is built from RGB ---
    property int  red:   255           // default 255/224/0 == Lotus yellow #ffe000
    property int  green: 224
    property int  blue:  0

    // --- fixed inks (the look is the artwork: there are no themes) ---
    readonly property string fg:      "#ffffff"     // primary readouts on black
    readonly property string fg2:     "#dbeee4"     // secondary text
    readonly property string fgDim:   "#8fb5a3"     // units / hints
    readonly property string redSoft: "#ff7777"
    // neutral gray of the given level (0 = black .. 255 = white): panels, tracks, borders
    function gray(v) { return "#" + hx(v) + hx(v) + hx(v); }

    // --- units ---
    property int  speedunits: 0        // 0 = km/h, 1 = mph
    property int  distunits:  2        // 0 = km, 1 = miles, 2 = AUTO: follow SPEED UNIT (odometer + trip)
    property int  tempunits:  0        // coolant 0 = °C, 1 = °F

    // --- bar-gauge ranges ---
    property real coolantHigh:   110   // °C (canonical) — coolant turns red at/above
    property real coolantLow:    60    // °C (canonical)
    property int  fuelHigh:      90
    property int  fuelLow:       15    // % — fuel bar turns red below this
    property int  fuelDamp:      6     // FUEL DAMP 0 = raw ... 20 = heaviest (default 6: ~5 s window; 20: ~16 s)
    property real oilTempHigh:   130   // °C (canonical)
    property real oilTempLow:    80    // °C (canonical)
    property int  oilTempUnits:  0     // 0 = °C, 1 = °F, 2 = OFF (blank)
    property real oilPressHigh:  90    // PSI (canonical)
    property real oilPressLow:   15    // PSI (canonical)
    property int  oilPressUnits: 1     // 0 = PSI, 1 = BAR, 2 = OFF  (sensor native BAR)
    property real batteryHigh:   14.8
    property real batteryLow:    11.8
    property real afrHigh:       1.02   // O2 limits stored in LAMBDA (1.02 = 15.0 AFR)
    property real afrLow:        0.82   //                            (0.82 = 12.0 AFR)
    property int  afrSource:     1     // O2 DISPLAY: 0 = AFR, 1 = LAMBDA, 2 = OFF
                                       // (o2data is native lambda -> afr is canonical AFR)
    // afr is canonical AFR; afrShown converts it to the selected display unit
    readonly property real afrShown: afrSource === 1 ? afr / 14.7   // LAMBDA
                                   : afr                            // AFR  (OFF hides the gauge)

    // Each unit/source setting has an OFF state (the highest value) that hides
    // that gauge cell entirely: oil-temp/oil-press/coolant OFF=2, AFR OFF=3.
    readonly property bool showOilTemp:  oilTempUnits  <= 1                 // °C/°F only; OFF(2) blank
    readonly property bool showOilPress: oilPressUnits !== 2
    readonly property bool showCoolant:  tempunits     !== 2
    readonly property bool showAfr:      afrSource     !== 2
    readonly property bool showPeak:     showPeakGauge                       // PEAK card occupies a chosen corner slot
    property bool showPeakGauge:     false  // SHOW PEAK GAUGE menu toggle (default off)
    property int  peakGaugePosition: 1      // PEAK POSITION: 1=top-left 2=top-right 3=bottom-left 4=bottom-right
    // which metrics the PEAK card lists (default RPM+SPEED = original behavior)
    property bool peakShowRpm:      true
    property bool peakShowSpeed:    true
    property bool peakShowAfr:      false
    property bool peakShowOilTemp:  false
    property bool peakShowOilPress: false
    property bool peakShowCoolant:  false
    // {label,text} per enabled metric, converted to the user's units at read time
    readonly property var peakRows: {
        var a = [];
        var rpmRow = { label: "RPM", text: String(Math.round(peakRpm)) };
        var spdRow = { label: (speedunits === 0 ? "KM/H" : "MPH"),
                       text: String(Math.round(speedunits === 0 ? peakSpeed : peakSpeed / 1.609)) };
        if (placementSwap) { if (peakShowSpeed) a.push(spdRow); if (peakShowRpm) a.push(rpmRow); }
        else               { if (peakShowRpm) a.push(rpmRow); if (peakShowSpeed) a.push(spdRow); }
        if (peakShowAfr)      a.push({ label: (afrSource === 1 ? "\u03BB" : "AFR"),
                                       text: peakFmtAfr(peakAfrMin) + "\u2013" + peakFmtAfr(peakAfrMax) });
        if (peakShowOilTemp)  a.push({ label: "OIL T", text: peakFmtTemp(peakOilTemp, oilTempUnits) });
        if (peakShowOilPress) a.push({ label: "OIL P", text: peakFmtPressRange(peakOilPressMin, peakOilPressMax) });
        if (peakShowCoolant)  a.push({ label: "COOL",  text: peakFmtTemp(peakCoolant, tempunits) });
        return a;
    }
    function peakFmtTemp(c, units) {
        if (c <= -1e8) return "--";
        return String(Math.round(units === 1 ? c * 9/5 + 32 : c)) + (units === 1 ? "\u00B0F" : "\u00B0C");
    }
    function peakFmtPressRange(lo, hi) {
        if (hi <= -1e8) return "--";
        if (oilPressUnits === 0) return String(Math.round(lo)) + "\u2013" + String(Math.round(hi)) + " PSI";
        return (lo / 14.5038).toFixed(1) + "\u2013" + (hi / 14.5038).toFixed(1) + " BAR";
    }
    function peakFmtAfr(a) {
        if (a <= -1e8 || a >= 1e8) return "--";
        return afrSource === 1 ? (a / 14.7).toFixed(2) : a.toFixed(1);
    }
    // peak-card corner coordinates + which corner gauge the card displaces
    // (the four gauges are cells under the arch: oil press over oil temp left of the gear, AFR over
    //  coolant right of it; the PEAK card takes the place of the cell it replaces)
    readonly property real peakX: (peakGaugePosition === 2 || peakGaugePosition === 4) ? 484 : 182
    readonly property real peakY: (peakGaugePosition === 1 || peakGaugePosition === 2) ? 194 : 248
    readonly property bool peakAtOilPress: showPeak && peakGaugePosition === 1
    readonly property bool peakAtAfr:      showPeak && peakGaugePosition === 2
    readonly property bool peakAtOilTemp:  showPeak && peakGaugePosition === 3
    readonly property bool peakAtCoolant:  showPeak && peakGaugePosition === 4
    function peakOccupies(k) {
        return (k === "oilpress" && peakAtOilPress) || (k === "afr"     && peakAtAfr)
            || (k === "oiltemp"  && peakAtOilTemp)  || (k === "coolant" && peakAtCoolant);
    }

    // --- TIRES (TPMS, IC7 firmware 6.03+), as in GTDash ----------------------
    //  The IC7 app provides a global "tpms" object from 6.03. Older firmware has no
    //  such object, so it is looked up safely: tp is null there and every tire
    //  reading falls back to "--". Tire order 0 FL, 1 FR, 2 RL, 3 RR.
    //  pressures[] are kPa gauge (-1 = no value yet), temperatures[] are deg C.
    //  The TIRES card takes over one gauge cell, like the PEAK card.
    property var tp: (typeof tpms !== 'undefined') ? tpms : null
    readonly property bool tpmsAvail: tp !== null && tp !== undefined
    readonly property bool tpmsLive:  tpmsAvail && tp.source !== "off"
    property int tireShow:       2     // 0 = OFF, 1 = ON, 2 = AUTO (only when TPMS data exists)
    property int tirePosition:   3     // 1=top-left 2=top-right 3=bottom-left 4=bottom-right gauge cell, 5 = right shelf (above the fuel bar)
    // on the shelf the card is drawn larger and takes the place of the RIGHT WING slot (logo, timer ...)
    readonly property bool tireOnShelf: showTires && tirePosition === 5
    // TIRES is also the last choice of the RIGHT WING row, so that row always says what owns the
    // shelf and can take it back. tireShelfSel = the shelf is set to TIRES (even if AUTO is still
    // waiting for data, when the RIGHT WING readout underneath shows meanwhile).
    readonly property bool tireShelfSel: tirePosition === 5 && tireShow !== 0
    function stepRightWing(dir) {      // 0..7 = the RIGHT WING readouts, 8 = TIRES
        var cur = tireShelfSel ? 8 : rightWing, nxt = ((cur + dir) % 9 + 9) % 9;
        if (nxt === 8) { tirePosition = 5; if (tireShow === 0) tireShow = 2; return; }
        if (cur === 8) tireShow = 0;       // the readout takes the shelf back: the tire card is switched off
        rightWing = nxt;                   // (its position stays SHELF, so Tires > Show brings it back here)
    }
    property int tirePressUnits: 2     // 0 = PSI, 1 = BAR, 2 = AUTO: the unit chosen in the IC7 Tyres settings (tpms.units)
    readonly property bool tireBar: tirePressUnits === 2 ? (tpmsAvail && String(tp.units).toLowerCase() === "bar") : tirePressUnits === 1
    property int tireTempUnits:  0     // 0 = deg C, 1 = deg F
    property int tireTempCold:  40     // deg C: tire shows the accent color (cold) below this
    property int tireTempHot:   90     // deg C: orange (hot) above this; green in between
    readonly property bool showTires: tireShow === 1 || (tireShow === 2 && tpmsLive)
    readonly property real tireX: tirePosition === 5 ? 668 : ((tirePosition === 2 || tirePosition === 4) ? 484 : 182)
    readonly property real tireY: tirePosition === 5 ? 306 : ((tirePosition === 1 || tirePosition === 2) ? 194 : 248)
    function tireOccupies(k) {
        if (!showTires) return false;
        return (k === "oilpress" && tirePosition === 1) || (k === "afr"     && tirePosition === 2)
            || (k === "oiltemp"  && tirePosition === 3) || (k === "coolant" && tirePosition === 4);
    }
    // TIRES and PEAK in the same slot: TIRES wins (the menu skips taken slots)
    readonly property bool peakBlockedByTires: showTires && showPeak && tirePosition === peakGaugePosition
    readonly property color tireColOk:  "#00e640"
    readonly property color tireColHot: "#ff8800"
    function tireArr(name, i, def) {
        if (!root.tpmsAvail) return def;
        var a = root.tp[name];
        return (a && a.length > i && a[i] !== undefined) ? a[i] : def;
    }
    function tireTempBand(i) {    // -1 cold, 0 in window, 1 hot
        var c = tireArr("temperatures", i, 0);
        return c < root.tireTempCold ? -1 : (c > root.tireTempHot ? 1 : 0);
    }
    function tirePressText(i) {
        var kpa = tireArr("pressures", i, -1);
        if (!root.tpmsLive || kpa < 0) return "--";
        return root.tireBar ? (kpa / 100).toFixed(2) : (kpa * 0.145038).toFixed(1);
    }
    function fmtTireTemp(c) {
        return Math.round(root.tireTempUnits === 1 ? (c * 9/5 + 32) : c) + (root.tireTempUnits === 1 ? "\u00B0F" : "\u00B0C");
    }
    function tireTempText(i) {
        if (!root.tpmsLive || tireArr("pressures", i, -1) < 0 || tireArr("statuses", i, 0) === 0) return "";
        var t = fmtTireTemp(tireArr("temperatures", i, 0));
        return tireLowBatt(i) ? t.slice(0, -1) : t;      // low sensor battery: the C / F letter makes room for the battery icon
    }
    // Low sensor battery. GTDash tests "=== true", which only matches a real boolean; a source
    // that reports the flag as a number or text (1 / "1") never matched, so nothing showed.
    function tireLowBatt(i) {
        var v = tireArr("lowBatteries", i, false);
        return v === true || v === "true" || v === "1" || (typeof v === "number" && v > 0);
    }
    // next free slot for a card, skipping the slot the other card is using
    function nextSlot(cur, dir, taken, count) {
        var v = cur, m = count || 4;
        for (var n = 0; n < m; n++) { v = ((v - 1 + dir) % m + m) % m + 1; if (v !== taken) return v; }
        return cur;
    }

    // --- display ---
    property int  nightlight: 0        // 0..100 night dimmer (0 = off)

    // accent color assembled from the RGB scheme
    function hx(n) { n = Math.max(0, Math.min(255, Math.round(n))); var s = n.toString(16); return (s.length < 2 ? "0" : "") + s; }
    readonly property string accent: "#" + hx(red) + hx(green) + hx(blue)
    // rpm-needle smoothing. The spring chases rpmDisplay toward the live rpm.
    // RPM DAMPING 1..10 sets the rpm-needle spring stiffness: 1 = snappiest
    // (tracks a throttle blip tightly), 10 = a calm, lazy gliding needle.
    // Geometric scale — each step multiplies stiffness by a constant ratio
    // (~0.63), so the *perceived* change is even across 1..10 instead of
    // bunching at the stiff end. Measured settle (step to 5000 rpm, to within
    // 2%), desktop sim — approximate, confirm feel on hardware:
    //    damp  spring  settle        damp  spring  settle
    //     1     55.0   ~25 ms         6      5.2   ~175 ms
    //     2     34.4   ~50 ms         7      3.3   ~300 ms
    //     3*    21.5   ~75 ms         8      2.0   ~475 ms
    //     4     13.4   ~100 ms        9      1.3   ~900 ms
    //     5      8.4   ~150 ms        10     0.8   ~1400 ms
    //   (* = default)
    readonly property real springVal: 55.0 * Math.pow(0.8 / 55.0, (Math.max(1, Math.min(10, rpmDamp)) - 1) / 9.0)

    // ---- bundled UI font ---------------------------------------------------
    // The IC7's Qt does not alias the generic "sans-serif" to a sans font (it
    // falls back to a serif), so we ship DejaVu Sans and use it explicitly.
    FontLoader { id: uiFontR; source: "assets/DejaVuSans.ttf" }
    property bool menuGrid: true       // MENU GRID: moving tile background behind the settings screen
    FontLoader { id: uiFontB; source: "assets/DejaVuSans-Bold.ttf" }
    // unquoted family name for QML Text elements (the ListView menu)
    readonly property string menuFont: (uiFontR.status === FontLoader.Ready)
                                       ? uiFontR.name : "sans-serif"

    // ---- decoded telltales (inputsdata bits) ------------------------------
    property bool tRace:     demoRace || (inputs & 0x800000)
    property bool tSport:    inputs & 0x1000000
    property bool tLeft:     inputs & 0x40
    property bool tRight:    inputs & 0x80
    // The raw turn bits above track the car's flasher relay (i.e. the actual bulb).
    // Mirror that state directly so the dash telltale lights and darkens in sync
    // with the bulb. It's refreshed each 50 ms by the input poll below (the same
    // path the D-pad uses, robust on backends that don't emit change signals). No
    // dash-side blink timer is applied here, so there is only one blinker (the
    // relay) -- that both keeps them in phase and avoids the earlier beat that
    // dropped blinks.
    property bool tLeftActive:  false
    property bool tRightActive: false

    // ---- spring-damped rpm + animation clock ------------------------------
    property real rpmDisplay: 0
    // damping 0.55 settles fast with little overshoot (was 0.30 = bouncy/slow).
    readonly property real springDamp: 0.30 + springVal * 0.025   // paired to the stiffness: clean settle, ~no bounce across the range
    Behavior on rpmDisplay { SpringAnimation { spring: root.springVal; damping: root.springDamp; epsilon: 1 } }
    onRpmChanged: { rpmDisplay = rpm; if (!demoOn && rpm > peakRpm) peakRpm = rpm; engCheck(); }

    // ---- power-on self-test sweep ------------------------------------------
    //  On boot, sweep the tach 0 -> max -> 0 while every telltale and shift
    //  light is lit, then hand over to live data. `selfTest` gates the readouts
    //  so the sweep value (not the engine-off placeholder) is shown. rpmShown is
    //  what the tach, rpm number and shift lights read.
    property bool  selfTest: true
    property real  sweepRpm: 0
    property real  settle:   0   // 0 = showing the swept value, 1 = eased onto live
    // during the test the tach sweeps up, then eases from the peak onto the live
    // value so nothing snaps when the test hands over to real data
    readonly property real rpmShown: selfTest ? (sweepRpm * (1 - settle) + rpmDisplay * settle) : rpmDisplay
    // 0..1 sweep progress; drives every bar during the power-on self-test
    readonly property real sweepFrac: Math.max(0, Math.min(1, sweepRpm / Math.max(1, rpmmax)))
    SequentialAnimation {
        id: bootSweep; running: false
        // sweep the tach + every bar up to full
        NumberAnimation { target: root; property: "sweepRpm"; from: 0; to: root.rpmmax; duration: 850; easing.type: Easing.OutCubic }
        PauseAnimation  { duration: 200 }
        // then ease everything from full down onto the real live values (no snap)
        NumberAnimation { target: root; property: "settle";   from: 0; to: 1;            duration: 700; easing.type: Easing.InOutCubic }
        ScriptAction    { script: root.selfTest = false }
    }

    // ---- ignition-off mode (IC7 firmware 6.04+) -----------------------------
    //  The user can keep the driving screen running at ignition off (mode 3). The
    //  screen is then NOT reloaded at ignition on, so Component.onCompleted does not
    //  run again and the power-on self-test would never replay: it is started from
    //  the ignition-on edge instead. In modes 0-2 (blank / logo / battery) the screen
    //  is reloaded at ignition on and onCompleted plays it, so the edge is ignored.
    //  The mode is read at the edge, straight from the host (not a binding), and is
    //  0 on firmware that has no can204data.
    function ignitionOffMode() {       // 0 blank, 1 logo, 2 battery, 3 driving screen
        try {
            var src = (typeof realtimedata !== 'undefined' && realtimedata) ? realtimedata : root.d;
            var a = src ? src.can204data : undefined;
            if (a !== undefined && a !== null && a.length > 9) return Number(a[9]) & 0x03;
        } catch (e) {}
        return 0;
    }
    readonly property bool ignitionOn: (inputs & 0x01) !== 0
    onIgnitionOnChanged: if (ignitionOn && !selfTest && ignitionOffMode() === 3) playWelcome()
    function playWelcome() {           // the same sweep + slide-in as at load
        selfTest = true; settle = 0; sweepRpm = 0;
        bootSweep.restart(); introAnim.restart();
    }

    // ---- fuel-bar damping --------------------------------------------------
    //  Tank fuel sloshes under cornering / braking / hills, so the bar is eased
    //  toward the live reading with a velocity limit: rapid slosh averages out
    //  because the bar can only move so fast and the transient targets cancel.
    //  FUEL DAMP 0 = raw/instant; 1 = light (settles in ~1-2s) ... 20 = heaviest
    //  (slow glide, ~8-10s, ignores transient slosh). fuelLevel is what every
    //  fuel readout reads (bar fill, low-fuel color, pump telltale).
    readonly property real fuelVel: Math.max(8.0, 75.0 - (fuelDamp - 1) * 8.0)   // %/sec: 75 at damp 1, down to a floor of 8 from damp 10 up
    property real fuelDisplay: 0
    Behavior on fuelDisplay { SmoothedAnimation { velocity: root.fuelVel } }
    // ---- trimmed-mean (median-window) fuel filter --------------------------
    //  Ring buffer of raw samples, sorted each tick; only the CENTER slice is
    //  averaged, so slosh spikes/dropouts sort to the ends and get discarded
    //  (no matching opposite transient needed to cancel them). fuelDamp sets the
    //  window: 0 = raw/off, 1 -> 6 samples (~1.5s) ... 9 -> 30 (~7.5s) ... 20 -> 63 (~16s). The
    //  filtered value feeds the smooth glide above.
    property var  fuelBuf: []
    readonly property int fuelWin: (fuelDamp <= 0) ? 1 : (3 + fuelDamp * 3)
    property real fuelFiltered: 0
    // Sample straight from the firmware when it is there: some IC7 builds update
    // fueldata without a change signal, which would leave the `fuel` binding stale
    // (same refinement as RaceX's FuelFilter).
    function fuelNow() {
        if (root.d && root.d.fueldata !== undefined) {
            var v = Number(root.d.fueldata);
            if (!isNaN(v)) return v;
        }
        return root.fuel;
    }
    function fuelSampleTick() {
        if (fuelDamp <= 0) return;                             // raw mode: filter idle
        var b = root.fuelBuf;
        b.push(root.fuelNow());
        while (b.length > root.fuelWin) b.shift();
        root.fuelBuf = b;
        var n = b.length;
        var a = b.slice().sort(function(x, y){ return x - y; });
        var center = Math.max(1, Math.round(n * 0.4));   // keep ~40% of the window
        var trim = Math.floor((n - center) / 2);         // drop the low/high ends
        var sum = 0, cnt = 0;
        for (var i = trim; i < n - trim; i++) { sum += a[i]; cnt++; }
        root.fuelFiltered = cnt > 0 ? sum / cnt : a[Math.floor(n / 2)];
    }
    Timer { interval: 250; repeat: true; running: root.fuelDamp > 0; onTriggered: root.fuelSampleTick() }
    onFuelFilteredChanged: fuelDisplay = fuelFiltered
    readonly property real fuelLevel: (fuelDamp <= 0) ? fuel : fuelDisplay
    // fuel bar fill fraction — follows the self-test sweep, else the live level
    readonly property real fuelBarFrac: selfTest ? (sweepFrac * (1 - settle) + (fuelLevel / 100) * settle) : fuelLevel / 100

    // Rev-lag debug overlay: set true to compare raw vs smoothed rpm when
    // tuning a dash's needle response. Off for normal use.
    property bool showRawRpm: false
    // Raw-sensor overlay: set true to see the RAW values the host sends, to
    // verify unit/scale assumptions (e.g. is oilpressuredata really PSI?). Off
    // for normal use.
    property bool showRawSensors: false

    // ---- repaint ----------------------------------------------------------
    //  The dash is declarative scene-graph nodes over static artwork images.
    //  The tach blocks/glow, readouts, telltales and buttons update themselves
    //  through bindings — there is no canvas and nothing to repaint by hand.

    // ---- derived ----------------------------------------------------------
    property bool overrev: rpmShown >= shiftNow      // crossed the shift value (per gear, see shiftNow)
    // engine off / key-on-engine-off: rpm sits at 0 (a running engine idles well
    // above 0). Used to show a centerd placeholder instead of a lone right-aligned
    // "0", which looks lost in the fixed-width box until the car starts.
    property bool engineOff: !selfTest && Math.round(rpmShown) < 1
    // RPM / Speed placement: false (default) keeps RPM big on top with speed
    // below; true swaps them. Each value keeps its own formatting (fixed-width
    // rpm, speed unit, engine-off dashes); only the slot it occupies changes.
    property bool placementSwap: false
    // Hide the 1k tach scale numbers when true (default false = shown).
    property bool hideTachNums: false
    // Hide the three shift lights below the tach when true (default false).
    property bool hideShiftLights: false
    property bool showModeButtons: false   // RACE/SPORT buttons hidden unless enabled (some models lack them)
    property int  vShift: 0                 // V-SHIFT: move whole dash up/down (tall-driver aid), +/-40px
    property int  speedShown: (speedunits === 0) ? speed : Math.round(speed / 1.609)
    property string gearLabel: {
        if ((root.inputs & 0x4000000) !== 0) return "R";   // reverse bit forces "R"
        switch (gearpos) {
            case 0: return "N"; case 9: return "P"; case 10: return "R";
            default: return (gearpos >= 1 && gearpos <= 8) ? String(gearpos) : "N";
        }
    }

    // ---- gauge helpers (one set per 'kind'; called from the declarative
    //  delegates below). Each reads live root.* values, so the QML bindings that
    //  call them update automatically when a reading or setting changes.
    function gaugeShown(k) {
        return k === "oiltemp" ? showOilTemp : k === "oilpress" ? showOilPress
             : k === "afr"     ? showAfr     : showCoolant;
    }
    function gaugeLabel(k) {
        return k === "oiltemp" ? "OIL TEMP" : k === "oilpress" ? "OIL PRESS"
             : k === "afr"     ? "AFR"      : "COOLANT";
    }
    function gaugeShort(k) {
        return k === "oiltemp" ? "OIL T" : k === "oilpress" ? "OIL P" : k === "afr" ? "AFR" : "COOL";
    }
    // scale text at fraction f (0 = LOW setting, 1 = HIGH setting), in the display unit
    function gaugeScale(k, f) {
        if (k === "oiltemp")  { var t = oilTempLow + f * (oilTempHigh - oilTempLow); return String(Math.round(oilTempUnits === 0 ? t : t * 9/5 + 32)); }
        if (k === "oilpress") { var q = oilPressLow + f * (oilPressHigh - oilPressLow); return oilPressUnits === 0 ? String(Math.round(q)) : (q / 14.5038).toFixed(1); }
        if (k === "afr")      { var l = afrLow + f * (afrHigh - afrLow); return afrSource === 0 ? (l * 14.7).toFixed(1) : l.toFixed(2); }
        var c = coolantLow + f * (coolantHigh - coolantLow);
        return String(Math.round(tempunits === 0 ? c : c * 9/5 + 32));
    }
    function gaugeWarn(k) {
        if (k === "oiltemp")  return oiltemp  >= oilTempHigh;
        if (k === "oilpress") return (engRun && oilPressShown <= oilPressLow) || oilPressShown >= oilPressHigh;
        if (k === "afr")      { var l = afr / 14.7; return l < afrLow || l > afrHigh; }
        return watertemp >= coolantHigh;   // coolant
    }
    function gaugeFrac(k) {
        var f;
        if (k === "oiltemp")       f = (oiltemp  - oilTempLow)  / Math.max(1, oilTempHigh  - oilTempLow);
        else if (k === "oilpress") f = (oilPressShown - oilPressLow) / Math.max(1, oilPressHigh - oilPressLow);
        else if (k === "afr")    { var l = afr / 14.7; f = (l - afrLow) / Math.max(0.001, afrHigh - afrLow); }
        else                       f = (watertemp - coolantLow) / Math.max(1, coolantHigh - coolantLow);
        return Math.max(0, Math.min(1, f));
    }
    function gaugeVal(k) {
        if (k === "oiltemp")  return String(Math.round(oilTempUnits === 0 ? oiltemp : oiltemp * 9/5 + 32));
        if (k === "oilpress") return oilPressUnits === 0 ? String(Math.round(oilPressShown)) : (oilPressShown / 14.5038).toFixed(1);
        if (k === "afr")      return afrSource === 0 ? afrShown.toFixed(1) : afrShown.toFixed(2);
        return String(Math.round(tempunits === 0 ? watertemp : watertemp * 9/5 + 32));   // coolant
    }
    function gaugeUnit(k) {
        if (k === "oiltemp")  return oilTempUnits  === 0 ? "\u00B0C" : "\u00B0F";
        if (k === "oilpress") return oilPressUnits === 0 ? "PSI" : "BAR";
        if (k === "afr")      return afrSource === 1 ? "\u03BB" : "";
        return tempunits === 0 ? "\u00B0C" : "\u00B0F";   // coolant
    }

    // odo/trip distance conversion (km native -> selected unit)
    readonly property bool distMiles: distunits === 2 ? (speedunits === 1) : (distunits === 1)
    readonly property string distUnit: distMiles ? " mi" : " km"
    // Both in tenths of the display unit, always rounded DOWN (never more than driven), with
    // RaceX's factor and epsilon so the two dashes show the same numbers. The tiny epsilon
    // only stops float noise like 999.9999999 from dropping a unit.
    readonly property real kmToMi: 0.621371
    readonly property int odoTenths:  Math.floor((distMiles ? odoRaw  * kmToMi : odoRaw)  + 1e-6)
    readonly property int tripTenths: Math.floor((distMiles ? tripRaw * kmToMi : tripRaw) + 1e-6)


    // =======================================================================
    //  THE GAUGE — static artwork images under (and over) a declarative,
    //  GPU-composited layer for everything that moves.
    // =======================================================================

    property bool blinkOn: true          // shared 420 ms blink phase (warnings / shift flash)

    // =======================================================================
    //  HETHEL RACE visuals — shared geometry, color and animation state
    // =======================================================================
    // ---- rev-bar geometry: the same numbers the artwork export uses (assets/face_bg.png
    //      is drawn from them). 32 outlined blocks on a circle centered at (400, 452.1),
    //      from radius 378 to 444, 3.919 degrees apart, fanned evenly about the vertical,
    //      so the left and right halves of the dash are mirror images. (The PSD's own
    //      arc sits 1.5 px left of center and is slightly lopsided; the export fixes that.)
    //      The scale is the one painted on the face: "1" at the first block, "9" after
    //      the last, so each block is 250 rpm and the bar runs 1000 .. 9000 rpm. Angles
    //      are degrees from vertical: arcStart (1000 rpm, left) .. arcStart + arcSpan.
    readonly property real arcCx:    400
    readonly property real arcCy:    452.1
    readonly property real arcRi:    378       // inner edge of the blocks
    readonly property real arcRo:    444       // outer edge of the blocks
    readonly property real arcStart: -62.704
    readonly property real arcSpan:  125.408
    readonly property int  rpmMin:   1000      // rpm at the first block (the "1" on the face)
    readonly property int  segStep:  250
    readonly property int  segCount: 32
    readonly property real segDeg:   arcSpan / segCount
    readonly property real segW:     20.5      // lit fill: just inside the drawn outline
    function arcTheta(v) { return arcStart + Math.max(0, Math.min(1, (v - rpmMin) / Math.max(1, rpmmax - rpmMin))) * arcSpan; }
    // inks for text + lines on the yellow face
    readonly property string faceInk:   "#0b0b0b"
    readonly property string faceRed:   "#c41212"      // over-rev text on the face
    readonly property string faceGreen: "#0a5a2a"
    readonly property string faceDim:   "#70000000"    // engine-off placeholders
    // index of the last lit block (block i covers rpmMin + i * 250 upward). An int,
    // so the block bindings only re-evaluate when the revs cross a block — not on
    // every frame. The first block is lit whenever the engine turns (the painted
    // scale starts at 1000, above a normal idle).
    readonly property int litIndex: rpmShown < 300 ? -1 : Math.max(0, Math.floor((rpmShown - rpmMin + 30) / segStep))

    // lit blocks of the gauges, fuel bar and accel bar (white, as the lit rev blocks)
    readonly property string fillCol: "#f4f4f4"
    function segColor(v) {
        var W = Qt.rgba(1, 1, 1, 1), R = Qt.rgba(1, 0.16, 0.16, 1);
        if (barColors === 1) {                                    // ZONES
            if (v >= redFrom)    return R;
            if (v >= yellowFrom) return Qt.rgba(1, 224 / 255, 0, 1);
            if (v >= greenFrom)  return Qt.rgba(31 / 255, 208 / 255, 113 / 255, 1);
            return W;
        }
        if (v >= rpmredline) return R;
        if (barColors === 0) return W;                            // WHITE
        var t = (v / Math.max(1, rpmredline) - 0.42) / 0.30;      // BLEND: green->white over 42%..72% of SHIFT RPM
        t = Math.max(0, Math.min(1, t));
        return Qt.rgba((31 + (255 - 31) * t) / 255, (208 + (255 - 208) * t) / 255, (113 + (255 - 113) * t) / 255, 1);
    }

    // ---- power-on intro: the gauge cells slide in from the sides and the center
    //      fades up while the rev bar does its self-test sweep.
    property real intro: 0
    NumberAnimation { id: introAnim; target: root; property: "intro"; from: 0; to: 1; duration: 900; easing.type: Easing.OutCubic }

    // ---- gear-change pop: the gear digit punches up and settles, with an accent
    //      flash behind it. Event-driven (runs only on a gear change).
    property real gearScale: 1
    property real gearFlash: 0
    ParallelAnimation {
        id: gearPop
        SequentialAnimation {
            NumberAnimation { target: root; property: "gearScale"; to: 1.30; duration: 60 }
            NumberAnimation { target: root; property: "gearScale"; to: 1.00; duration: 280; easing.type: Easing.OutBack }
        }
        NumberAnimation { target: root; property: "gearFlash"; from: 0.8; to: 0; duration: 450; easing.type: Easing.OutQuad }
    }
    // gear slide: on a shift the new number slides in from the side and grows into
    // place while the old one shrinks away to the other side (upshifts from the right,
    // downshifts from the left). Reverse / park (in or out) just pop. FX: GEAR ROLL
    // off falls back to the pop for every change.
    readonly property int gearTop: (gearpos === 7 || gearpos === 8) ? 8 : 6
    readonly property var gearSeq: gearTop === 8 ? ["N","1","2","3","4","5","6","7","8"] : ["N","1","2","3","4","5","6"]
    property string gearLast: "N"       // digit shown before the latest change
    property string gearOld:  "N"       // digit sliding out
    property real   gearRoll: 1         // 0 = old digit showing ... 1 = new digit settled
    property int    gearDir:  1         // +1 upshift, -1 downshift
    function gearOrd(l) { return l === "R" ? -1 : ((l === "N" || l === "P") ? 0 : parseInt(l)); }
    NumberAnimation { id: gearRollAnim;  target: root; property: "gearRoll";  from: 0;   to: 1; duration: 260; easing.type: Easing.OutCubic }
    NumberAnimation { id: gearFlashAnim; target: root; property: "gearFlash"; from: 0.8; to: 0; duration: 450; easing.type: Easing.OutQuad }
    onGearLabelChanged: {
        gearOld = gearLast; gearLast = gearLabel;
        if (selfTest) return;
        gearDir = gearOrd(gearLabel) >= gearOrd(gearOld) ? 1 : -1;
        var inStrip = gearSeq.indexOf(gearLabel) >= 0 && gearSeq.indexOf(gearOld) >= 0;
        if (fxRoll && inStrip) { gearRollAnim.restart(); gearFlashAnim.restart(); }
        else { gearRollAnim.stop(); gearRoll = 1; gearPop.restart(); }      // R / P: just pop
    }

    // ---- limiter stutter: at RPM LIMIT the last lit segments flicker fast
    readonly property bool limiting: fxLimiter && !selfTest && rpmShown >= rpmmax - 150
    property bool limPhase: true
    Timer { interval: 55; repeat: true; running: root.limiting; onTriggered: root.limPhase = !root.limPhase }

    // ---- launch mode: stationary with the revs up -> target band on the bar
    readonly property bool launchArmed: fxLaunch && !selfTest && speed < 3 && rpmShown >= 2000 && gearLabel !== "R"
    readonly property bool launchReady: launchArmed && Math.abs(rpmShown - launchRpm) <= 300
    property real launchFlash: 0
    NumberAnimation { id: launchGo; target: root; property: "launchFlash"; from: 1; to: 0; duration: 900; easing.type: Easing.OutQuad }
    onLaunchArmedChanged: if (!launchArmed && fxLaunch && speed >= 3) launchGo.restart()

    // ---- accel / brake bar: longitudinal g from the change in road speed over
    //      the last 0.5 s (10 Hz sampling; 1 g = 35.3 km/h per second)
    property var  spdBuf: []
    property real accelG: 0
    Timer {
        interval: 100; repeat: true; running: root.fxAccel || root.rightWing === 5
        onTriggered: {
            var b = root.spdBuf; b.push(root.speed); if (b.length > 6) b.shift();
            var g = (b.length > 1) ? (b[b.length - 1] - b[0]) / ((b.length - 1) * 0.1) / 35.3 : 0;
            g = Math.max(-1.2, Math.min(1.2, g));
            if (Math.abs(g - root.accelG) >= 0.02 || (g === 0 && root.accelG !== 0)) root.accelG = g;
        }
    }

    // ---- new-best flash: when the right wing shows MAX SPEED / MAX RPM and the
    //      session max is beaten, the value counts up and flashes green once the
    //      run-up ends. A new best 0-60 time flashes the same way.
    readonly property real maxTarget: rightWing === 2 ? (speedunits === 0 ? peakSpeed : peakSpeed / 1.609)
                                    : rightWing === 3 ? peakRpm : 0
    property real maxPrev: 0
    property real bestFlash: 0
    NumberAnimation { id: bestAnim; target: root; property: "bestFlash"; from: 1; to: 0; duration: 1100; easing.type: Easing.OutQuad }
    Timer { id: bestSettle; interval: 500; repeat: false; onTriggered: if (root.fxBest && !root.selfTest) bestAnim.restart() }
    onMaxTargetChanged: { if (maxTarget > maxPrev + 1) bestSettle.restart(); maxPrev = maxTarget; }

    // ---- RACE mode takeover (RACE input, 0x800000): the gauge cells shrink back
    //      and the gear grows.
    readonly property bool raceOn: fxRace && tRace
    property real raceAmt: raceOn ? 1 : 0
    Behavior on raceAmt { NumberAnimation { duration: 450; easing.type: Easing.OutCubic } }

    // ---- critical warning takeover: low oil pressure / coolant overtemp slide a
    //      red banner across the center (in, hold, out). The side box keeps pulsing.
    readonly property bool critOil:  !selfTest && showOilPress && engRun && oilPressShown <= oilPressLow
    readonly property bool critCool: !selfTest && showCoolant && watertemp >= coolantHigh
    readonly property bool critAny:  critOil || critCool
    property real bannerX: -800
    property string bannerText: ""
    SequentialAnimation {
        id: bannerAnim
        NumberAnimation { target: root; property: "bannerX"; from: -800; to: 0;   duration: 320; easing.type: Easing.OutCubic }
        PauseAnimation  { duration: 2600 }
        NumberAnimation { target: root; property: "bannerX"; from: 0;    to: 800; duration: 320; easing.type: Easing.InCubic }
    }
    // 700 ms confirm so the oil-pressure build-up at engine start does not fire it
    Timer { id: critConfirm; interval: 700; repeat: false
            onTriggered: if (root.critAny && root.fxBanner) {
                root.bannerText = root.critOil ? "LOW OIL PRESSURE" : "COOLANT OVERTEMP";
                bannerAnim.restart(); } }
    onCritOilChanged:  if (critOil)  critConfirm.restart()
    onCritCoolChanged: if (critCool) critConfirm.restart()

    // ---- cold-engine rev ceiling: until the oil reaches OIL TEMP LOW the bar
    //      shows a blue band above a reduced ceiling, which rises from 55 % of
    //      SHIFT RPM (50 deg C below OIL TEMP LOW) to 100 % as the oil warms.
    readonly property bool coldActive: fxCold && !selfTest && showOilTemp && oiltemp < oilTempLow
    readonly property real coldCeil: rpmredline * (0.55 + 0.45 * Math.max(0, Math.min(1, (oiltemp - (oilTempLow - 50)) / 50)))
    readonly property int  coldIndex: coldActive ? Math.ceil(coldCeil / segStep) : 99999

    // ---- shutdown sweep: when a running engine stops, everything slides / fades
    //      out (mirror of the power-on intro), then returns for key-on readings. It
    //      ends with the gauges back in place, so it also suits ignition-off mode 3,
    //      where the screen stays visible after the engine stops.
    // Triggered from the RAW rpm with hysteresis (running above 300, stopped below
    // 50), so it fires at once and does not wait for the damped needle to reach 0.
    property bool engRun: false
    property bool engRunDemo: false        // "running" came from the FX demo's simulated rpm
    function engCheck() {
        if (rpm > 300) { if (!engRun) engRunDemo = demoOn; engRun = true; }
        else if (rpm < 50 && engRun) {
            engRun = false;
            // a real stop, or the Shutdown sweep demo itself — never the end of another demo
            var show = demoOn ? (demoKey === "fxShutdown") : !engRunDemo;
            if (show && fxShutdown && !selfTest) shutdownAnim.restart();
        }
    }
    SequentialAnimation {
        id: shutdownAnim
        NumberAnimation { target: root; property: "intro"; to: 0; duration: 520; easing.type: Easing.InCubic }
        PauseAnimation  { duration: 500 }
        NumberAnimation { target: root; property: "intro"; to: 1; duration: 700; easing.type: Easing.OutCubic }
    }

    // ---- rev tell-tale: a marker that rides the peak of each rev, holds for a
    //      moment, then falls back (race-tach tell-tale). Idle when revs are steady.
    property real rpmTell: 0
    onRpmShownChanged: {
        if (selfTest) return;
        if (rpmShown >= rpmTell) { tellFall.stop(); rpmTell = rpmShown; tellHold.restart(); }
        else if (!tellFall.running && !tellHold.running) tellHold.restart();
    }
    onRpmTellChanged: if (rpmTell < rpmShown) { tellFall.stop(); rpmTell = rpmShown; }
    Timer { id: tellHold; interval: 1400; repeat: false; onTriggered: tellFall.start() }
    NumberAnimation { id: tellFall; target: root; property: "rpmTell"; to: 0; duration: 1800; easing.type: Easing.InQuad }

    // ---- live dash view (wrapped so the settings page can show a preview) --
    Rectangle { anchors.fill: parent; z: -3; color: root.gray(1) }   // settings-screen backdrop
    // Moving tile grid behind the settings screen (GridBackground.qml, from the
    // AgeSolo dash). A GPU shader that animates only while the menu is open; the
    // MENU GRID setting turns it off (plain backdrop above).
    GridBackground {
        anchors.fill: parent
        z: -2
        opacity: (root.menuGrid && root.menuOpen) ? 1 : 0
        Behavior on opacity { NumberAnimation { duration: 420 } }
        visible: opacity > 0
        backColor:   root.gray(2)
        backColor2:  root.gray(1)
        tileColor:   root.gray(18)
        tileColor2:  root.gray(6)
        edgeColor:   root.gray(60)
        accentColor: root.accent
        tilt: 0.7
    }
    Item {
        id: dashView
        width: 800; height: 480
        // 0 = full screen, 1 = shrunk into the settings frame (x 446, y 86, 43.5 %)
        property real menuAmt: root.menuOpen ? 1 : 0
        Behavior on menuAmt { NumberAnimation { duration: 420; easing.type: Easing.OutCubic } }
        transformOrigin: Item.TopLeft
        x: 446 * menuAmt; y: 86 * menuAmt
        scale: 1 - 0.565 * menuAmt
        Item {
            id: dashShift
            anchors.fill: parent
            // the whole dash sits 10 px below the artwork's own position (the PSD runs to the very top
            // of the screen and leaves the bottom empty); V-SHIFT is added on top of that. It lives
            // here so the live preview shows it too.
            transform: Translate { y: root.vShift + 10 }

    // ---- STATIC layer: the artwork ------------------------------------------
    //  assets/face_bg.png is a plain black backdrop with the outlined (unlit) rev
    //  blocks from the PSD, all white, flattened into one opaque image.
    Image { id: bg; anchors.fill: parent; source: "assets/face_bg.png" }

    // ---- REV BAR (declarative, GPU-composited) -----------------------------
    //  One Rectangle per segStep (250) rpm, rotated onto the arch, lit by `litIndex`.
    //  Lighting is instant; un-lighting fades, which leaves a short comet tail
    //  when the revs drop. A wide low-opacity sibling per segment is the glow.
    //  Past SHIFT RPM the whole lit bar turns red and flashes.
    Item {
        id: tachLit
        anchors.fill: parent

        Repeater {
            model: root.segCount
            delegate: Item {
                id: seg
                readonly property int    v:      root.rpmMin + index * root.segStep     // rpm at the start of this block
                readonly property bool   major:  (v % 1000) === 0
                readonly property bool   lit:    index <= root.litIndex
                readonly property real   th:     root.arcStart + (index + 0.5) * root.segDeg            // block center
                readonly property real   thR:    th * Math.PI / 180
                readonly property real   ri:     root.arcRi
                readonly property real   ro:     root.arcRo
                readonly property real   rmid:   (ri + ro) / 2
                readonly property real   px:     root.arcCx + rmid * Math.sin(thR)
                readonly property real   py:     root.arcCy - rmid * Math.cos(thR)
                readonly property color  zoneCol: root.segColor(v)
                readonly property color  litCol:  root.overrev ? "#ff2a2a" : zoneCol
                readonly property bool   hot:    root.fxBloom && v >= root.revRedStart             // redline bloom
                readonly property bool   cold:   index >= root.coldIndex && v < root.revRedStart   // cold-oil band
                readonly property bool   lim:    root.limiting && index > root.litIndex - 2        // limiter stutter

                Rectangle {   // soft glow (wider + stronger in the red zone)
                    width: root.segW + (seg.hot ? 14 : 8); height: seg.ro - seg.ri + (seg.hot ? 10 : 4); radius: 5
                    antialiasing: true
                    color: seg.litCol
                    opacity: seg.lit ? (seg.hot ? 0.36 : 0.24) : 0
                    x: seg.px - width / 2; y: seg.py - height / 2
                    rotation: seg.th
                }
                Rectangle {   // lit segment (overdraws the dim baseline on bg)
                    width: root.segW; height: seg.ro - seg.ri - 5      // inside the outline drawn on the artwork
                    antialiasing: true
                    color: (seg.lit || !seg.cold) ? seg.litCol : "#3a9dff"
                    opacity: seg.lit ? ((seg.lim && !root.limPhase) ? 0.10
                                        : ((root.overrev && !root.blinkOn) ? 0.45 : 1))
                                     : (seg.cold ? 0.55 : 0)
                    Behavior on opacity { NumberAnimation { duration: seg.lit ? 0 : 170 } }   // fade OUT only -> comet tail
                    x: seg.px - width / 2; y: seg.py - height / 2
                    rotation: seg.th
                }
                Rectangle {   // red outline over the white one painted on the artwork, from the red point up
                              // (SHIFT RPM, or RED FROM when BAR COLORS is ZONES)
                    visible: seg.v >= root.revRedStart
                    width: 26; height: seg.ro - seg.ri      // covers the 25.6 x 65.6 outline drawn in face_bg.png
                    antialiasing: true
                    color: "transparent"; border.width: 2; border.color: "#db3424"
                    x: seg.px - width / 2; y: seg.py - height / 2
                    rotation: seg.th
                }
            }
        }

        // white-hot leading edge riding the live rev position
        Item {
            id: revHead
            visible: root.rpmShown > 300
            readonly property real th:  root.arcTheta(root.rpmShown)
            readonly property real thR: th * Math.PI / 180
            readonly property real ro:  root.arcRo
            readonly property bool hot: root.fxBloom && root.rpmShown >= root.revRedStart
            readonly property real rm:  (root.arcRi + ro) / 2
            Rectangle {
                width: root.segW + (revHead.hot ? 34 : 14); height: revHead.ro - root.arcRi + (revHead.hot ? 34 : 18); radius: 9
                antialiasing: true; color: revHead.hot ? "#ff5a3a" : root.fg; opacity: revHead.hot ? 0.30 : 0.16
                Behavior on width { NumberAnimation { duration: 180 } }
                x: root.arcCx + revHead.rm * Math.sin(revHead.thR) - width / 2
                y: root.arcCy - revHead.rm * Math.cos(revHead.thR) - height / 2
                rotation: revHead.th
            }
        }

        // tell-tale marker (peak of the last rev; holds, then falls back)
        Rectangle {
            id: tellMark
            readonly property real th:  root.arcTheta(root.rpmTell)
            readonly property real thR: th * Math.PI / 180
            readonly property real ro:  root.arcRo + 5
            readonly property real rm:  (root.arcRi + ro) / 2
            width: 3; height: ro - root.arcRi + 4
            antialiasing: true
            color: root.rpmTell >= root.revRedStart ? "#ff5555" : root.accent
            opacity: (!root.selfTest && root.rpmTell > root.rpmShown + 150) ? 1 : 0
            Behavior on opacity { NumberAnimation { duration: 200 } }
            x: root.arcCx + rm * Math.sin(thR) - width / 2
            y: root.arcCy - rm * Math.cos(thR) - height / 2
            rotation: th
        }
    }

    // ---- FACE (artwork layer ABOVE the rev bar) -------------------------------
    //  The yellow face with its notched edge, the outer panel, the lower panel and
    //  the white edge lines, exported from the PSD with a transparent background.
    //  It sits over the lit rev blocks, so the notches mask the block roots exactly
    //  as drawn. The 1-9 scale numbers are their own image (HIDE TACH NUMS).
    // The image starts 10 px above the artwork's top edge: the PSD cuts the thin rim over the
    // blocks flat at y = 0, so the export completes its crown in those extra rows.
    Image { id: faceTop; x: 0; y: -10; width: 800; height: 419; source: "assets/face_top.png" }
    // Two copies of the numbers image, black and red; each digit is a clipped window
    // onto one of them, so a number turns red when its rpm reaches the red point.
    Repeater {
        model: root.hideTachNums ? [] : [[0, 196, 20, 31],
                                          [51, 117, 31, 33],
                                          [127, 52, 31, 33],
                                          [222, 11, 30, 33],
                                          [323, 0, 30, 32],
                                          [424, 11, 30, 33],
                                          [520, 52, 27, 33],
                                          [594, 117, 31, 33],
                                          [651, 196, 30, 31]]
        Item {
            x: 62 + modelData[0]; y: 70 + modelData[1]; width: modelData[2]; height: modelData[3]
            clip: true
            Image {
                x: -modelData[0]; y: -modelData[1]; width: 684; height: 227
                source: ((index + 1) * 1000 >= root.revRedStart) ? "assets/face_numbers_red.png" : "assets/face_numbers.png"
            }
        }
    }

    // ---- RPM NEEDLE (above the ring): a needle (accent color) at the live rev position that
    //      runs from the top of the bar down through the ring and into the scale
    //      numbers. One rotated Rectangle, GPU-composited.
    Rectangle {
        id: revNeedle
        visible: root.rpmShown >= root.rpmMin - 40      // below the painted scale there is nothing to point at
        readonly property real th:  root.arcTheta(root.rpmShown)
        readonly property real thR: th * Math.PI / 180
        readonly property real rIn: root.arcRi - 20
        readonly property real rOut: root.arcRo + 4 + 4 * root.raceAmt
        readonly property real rm:  (rIn + rOut) / 2
        width: 5; height: rOut - rIn; radius: 2
        antialiasing: true
        color: "#e8161e"; border.width: 1; border.color: "#60000000"
        x: root.arcCx + rm * Math.sin(thR) - width / 2
        y: root.arcCy - rm * Math.cos(thR) - height / 2
        rotation: th
    }

    // ---- markers on the rev bar: launch target band --------------------------
    Item {
        id: barMarks
        anchors.fill: parent
        Item {        // shift point for the current gear (only when a per-gear value is set)
            id: shiftPin
            readonly property real th:  root.arcTheta(root.shiftMark)
            readonly property real thR: th * Math.PI / 180
            readonly property real ro:  root.arcRo
            // only in a forward gear: in neutral, reverse or park there is no shift to mark
            opacity: (root.shiftByGear && !root.selfTest && root.shiftGear >= 1 && root.shiftGear <= 6) ? 1 : 0
            Behavior on opacity { NumberAnimation { duration: 200 } }
            visible: opacity > 0.01
            Rectangle {   // pointer just outside the bar
                // white with a black edge: reads on the yellow panel and on the black alike
                width: 11; height: 18; radius: 3; antialiasing: true
                color: "#ffffff"; border.width: 2; border.color: "#000000"
                x: root.arcCx + (shiftPin.ro + 10) * Math.sin(shiftPin.thR) - width / 2
                y: root.arcCy - (shiftPin.ro + 10) * Math.cos(shiftPin.thR) - height / 2
                rotation: shiftPin.th
            }
            Rectangle {   // hairline across the bar at that rpm
                readonly property real rm: (root.arcRi + shiftPin.ro) / 2
                width: 5; height: shiftPin.ro - root.arcRi + 2; antialiasing: true
                color: "#ffe000"; border.width: 1; border.color: "#000000"
                x: root.arcCx + rm * Math.sin(shiftPin.thR) - width / 2
                y: root.arcCy - rm * Math.cos(shiftPin.thR) - height / 2
                rotation: shiftPin.th
            }
        }
        Repeater {    // launch band edges (LAUNCH RPM +/- 300)
            model: [ -300, 300 ]
            Rectangle {
                readonly property real v:   root.launchRpm + modelData
                readonly property real th:  root.arcTheta(v)
                readonly property real thR: th * Math.PI / 180
                readonly property real ro:  root.arcRo + 12
                readonly property real rm:  (root.arcRi - 10 + ro) / 2
                width: 4; height: ro - root.arcRi + 10; radius: 2
                antialiasing: true
                color: root.launchReady ? root.fillCol : root.fg
                opacity: root.launchArmed ? 1 : 0
                Behavior on opacity { NumberAnimation { duration: 160 } }
                visible: opacity > 0.01
                x: root.arcCx + rm * Math.sin(thR) - width / 2
                y: root.arcCy - rm * Math.cos(thR) - height / 2
                rotation: th
            }
        }
    }

    // ---- DYNAMIC readout layer (declarative) -------------------------------
    //  Every readout is a scene-graph Text/Rectangle node bound to its value, so
    //  only the node that changed re-renders (on the GPU).
    Item {
        id: readouts
        anchors.fill: parent

        // ===== shift lights: the rev bar fills the top center of the artwork, so the
        // lights sit in the two black strips in the top corners, mirrored. Each lights
        // by its inputsdata bit OR by rpm (90 / 95 / 100 % of SHIFT RPM), from the
        // outside in; past the shift point everything lit flashes.
        Repeater {
            model: 2
            Row {
                readonly property bool rhs: index === 1
                visible: !root.hideShiftLights && !root.fxSeq
                layoutDirection: rhs ? Qt.RightToLeft : Qt.LeftToRight
                x: rhs ? 782 - width : 18; y: 1; spacing: 16
                Repeater {
                    model: [ { bit: 0x80000,  rpmFrac: 0.90 },
                             { bit: 0x100000, rpmFrac: 0.95 },
                             { bit: 0x200000, rpmFrac: 1.00 } ]   // shift 1 / 2 / 3
                    Image {
                        source: "assets/shiftlight.png"
                        height: 22
                        width: implicitHeight > 0 ? 22 * implicitWidth / implicitHeight : 32
                        fillMode: Image.PreserveAspectFit
                        smooth: true; antialiasing: true
                        opacity: {
                            var lit = ((root.inputs & modelData.bit) !== 0)
                                      || (root.rpmShown >= root.shiftNow * modelData.rpmFrac);
                            if (!lit) return 0.0;
                            return root.overrev ? (root.blinkOn ? 1.0 : 0.0) : 1.0;
                        }
                    }
                }
            }
        }

        // ===== sequential shift lights (FX: SEQ SHIFT LIGHTS): 12 LEDs, six in each
        // top corner, that fill from the outer ends toward the center — green,
        // yellow, red — from 82 % to 100 % of SHIFT RPM, then all of them flash. The
        // three inputsdata shift bits light the outer / middle / inner pairs as well.
        Repeater {
            model: 2
            Row {
                readonly property bool rhs: index === 1
                visible: !root.hideShiftLights && root.fxSeq
                layoutDirection: rhs ? Qt.RightToLeft : Qt.LeftToRight
                x: rhs ? 782 - width : 18; y: 7; spacing: 6
                Repeater {
                    model: 6
                    Rectangle {
                        readonly property int  pair: index                               // 0 = outer ... 5 = nearest the center
                        readonly property int  bit:  pair < 2 ? 0x80000 : (pair < 4 ? 0x100000 : 0x200000)
                        readonly property bool lit:  root.rpmShown >= root.shiftNow * (0.82 + 0.036 * pair)
                                                     || (root.inputs & bit) !== 0
                        width: 28; height: 11; radius: 5
                        color: !lit ? root.gray(16)
                             : (root.overrev ? (root.blinkOn ? "#ff2a2a" : "#3a0d0d")
                             : (pair < 2 ? "#1fd071" : (pair < 4 ? "#ffe000" : "#ff2a2a")))
                        border.width: 1; border.color: lit ? root.fg : root.gray(29)
                    }
                }
            }
        }

        // ===== gear, in the shield (center 400,200) =====
        Rectangle {   // accent flash behind the digit on a gear change
            x: 338; y: 136; width: 124; height: 112; radius: 14
            color: "#ffffff"; opacity: root.gearFlash * 0.6
            visible: opacity > 0.01
        }
        Rectangle {   // red "shift now" pulse inside the shield
            x: 338; y: 136; width: 124; height: 112; radius: 14
            color: "#ff2a2a"
            opacity: (root.overrev && root.blinkOn) ? 0.38 : 0
            Behavior on opacity { NumberAnimation { duration: 110 } }
            visible: opacity > 0.01
        }
        Rectangle {   // green "GO" flash when a launch moves off
            x: 338; y: 136; width: 124; height: 112; radius: 14
            color: root.fillCol; opacity: root.launchFlash * 0.7
            visible: opacity > 0.01
        }
        Item {
            x: 324; y: 122; width: 152; height: 140
            // slanted like italics with a shear (no italic font file needed), about the item's center
            transform: Matrix4x4 { matrix: Qt.matrix4x4(1, -0.16, 0, 0.16 * 70,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1) }
            opacity: root.intro
            Text {   // outgoing digit
                visible: root.gearRoll < 1
                text: root.gearOld
                color: root.faceInk; opacity: 1 - root.gearRoll
                font.family: root.menuFont; font.bold: true; font.pixelSize: 122
                anchors.centerIn: parent
                anchors.verticalCenterOffset: -1 + root.gearRoll * 30                       // sinks as it leaves
                anchors.horizontalCenterOffset: -root.gearDir * root.gearRoll * 84          // out to the far side
                scale: 1 - 0.80 * root.gearRoll
            }
            Text {   // current digit
                text: root.gearLabel
                color: root.overrev ? root.faceRed : root.faceInk
                opacity: 0.25 + 0.75 * root.gearRoll
                font.family: root.menuFont; font.bold: true; font.pixelSize: 122
                anchors.centerIn: parent
                anchors.verticalCenterOffset: -1 + (1 - root.gearRoll) * 30
                anchors.horizontalCenterOffset: root.gearDir * (1 - root.gearRoll) * 84     // in from the side it came from
                scale: root.gearScale * (1 + 0.10 * root.raceAmt) * (0.20 + 0.80 * root.gearRoll)
            }
        }

        // ===== primary readout: big, in the lower panel of the face. Default = SPEED;
        //       the RPM/SPEED SWAP setting puts RPM here instead. =====
        Text {
            id: bigNum
            readonly property bool isRpm: root.placementSwap
            text: root.engineOff ? (isRpm ? "––––" : "–––")
                                 : (isRpm ? String(Math.round(root.rpmShown / 10) * 10) : String(root.speedShown))
            color: root.engineOff ? root.faceDim
                 : ((isRpm && root.overrev) ? (root.blinkOn ? root.faceRed : "#7a0c0c") : root.faceInk)
            font.family: root.menuFont; font.bold: true; font.pixelSize: 58
            x: 300; width: 200; horizontalAlignment: Text.AlignHCenter
            fontSizeMode: Text.HorizontalFit; minimumPixelSize: 14
            height: 62; verticalAlignment: Text.AlignVCenter
            y: 330; opacity: root.intro
        }
        Text {   // its unit (or the launch prompt), on the face between the two tabs
            readonly property bool launchMsg: root.launchFlash > 0.05 || root.launchArmed
            text: root.launchFlash > 0.05 ? "GO"
                : root.launchArmed ? (root.launchReady ? "READY" : (root.rpmShown < root.launchRpm ? "REV UP" : "TOO HIGH"))
                : (bigNum.isRpm ? "RPM" : (root.speedunits === 0 ? "KM/H" : "MPH"))
            color: launchMsg ? ((root.launchFlash > 0.05 || root.launchReady) ? root.faceGreen : root.faceInk)
                             : (root.engineOff ? root.faceDim : root.faceInk)
            font.family: root.menuFont; font.bold: true; font.pixelSize: launchMsg ? 16 : 13
            font.letterSpacing: 2
            x: 310; width: 180; horizontalAlignment: Text.AlignHCenter
            height: 22; verticalAlignment: Text.AlignVCenter
            y: 307; opacity: root.intro
        }

        // ===== secondary live readout (RPM by default): left shelf, beside the lower panel =====
        Text {
            text: bigNum.isRpm ? (root.speedunits === 0 ? "KM/H" : "MPH") : "RPM"
            color: root.engineOff ? root.gray(63) : ((!bigNum.isRpm && root.overrev) ? "#ff5555" : root.accent)
            font.family: root.menuFont; font.bold: true; font.pixelSize: 11; font.letterSpacing: 2
            x: 30; y: 310; opacity: root.intro
        }
        Text {
            text: root.engineOff ? (bigNum.isRpm ? "–––" : "––––")
                                 : (bigNum.isRpm ? String(root.speedShown) : String(Math.round(root.rpmShown / 10) * 10))
            color: root.engineOff ? root.gray(63)
                 : ((!bigNum.isRpm && root.overrev) ? (root.blinkOn ? "#ff4040" : "#ff8a8a") : root.fg)
            font.family: root.menuFont; font.bold: true; font.pixelSize: 34
            x: 28; width: 122; horizontalAlignment: Text.AlignLeft
            fontSizeMode: Text.HorizontalFit; minimumPixelSize: 14
            height: 42; verticalAlignment: Text.AlignVCenter
            y: 324; opacity: root.intro
        }
        // ===== selectable slot (RIGHT WING setting): right shelf, beside the lower panel =====
        Text {
            visible: root.rightWing < 6 && !root.tireOnShelf
            text: root.rightWing === 0 ? (root.speedunits === 0 ? "0-100 KM/H" : "0-60 MPH")
                : root.rightWing === 1 ? "FUEL"
                : root.rightWing === 2 ? (root.speedunits === 0 ? "MAX KM/H" : "MAX MPH")
                : root.rightWing === 3 ? "MAX RPM"
                : root.rightWing === 4 ? "SESSION" : "PEAK G"
            color: root.accent
            font.family: root.menuFont; font.bold: true; font.pixelSize: 11; font.letterSpacing: 1
            x: 772 - width; y: 310; opacity: root.intro
        }
        Text {
            id: maxVal
            visible: root.rightWing < 6 && !root.tireOnShelf
            property real shown: root.maxTarget
            Behavior on shown { enabled: root.fxBest; NumberAnimation { duration: 380; easing.type: Easing.OutCubic } }   // count up
            text: root.rightWing === 0 ? (root.accState === 2 ? root.accNow.toFixed(1)
                                          : (root.accLast > 0 ? root.accLast.toFixed(2) : "––.–"))
                : root.rightWing === 1 ? (Math.round(root.fuelLevel) + "%")
                : root.rightWing === 2 ? String(Math.round(shown))
                : root.rightWing === 3 ? String(Math.round(shown / 10) * 10)
                : root.rightWing === 4 ? root.fmtSession(root.sessionSec)
                : ("+" + root.peakGAcc.toFixed(1) + " −" + root.peakGBrk.toFixed(1))
            color: root.bestFlash > 0.03 ? root.fillCol
                 : (root.rightWing === 0 && root.accState === 2) ? root.accent
                 : (root.rightWing === 1 && !root.selfTest && root.fuelLevel < root.fuelLow) ? "#ff5050" : root.fg
            scale: 1 + 0.16 * root.bestFlash
            transformOrigin: Item.Right
            font.family: root.menuFont; font.bold: true; font.pixelSize: root.rightWing === 5 ? 24 : 34
            x: 650; width: 122; horizontalAlignment: Text.AlignRight
            fontSizeMode: Text.HorizontalFit; minimumPixelSize: 12
            height: 42; verticalAlignment: Text.AlignVCenter
            y: 324; opacity: root.intro
        }

        // RIGHT WING = LOGO: shows assets/wing_logo.png (your own image; a PNG with a
        // transparent background works best). Scaled to fit a 136 x 86 box, aspect
        // kept. Loaded only when the option is selected.
        Image {
            id: wingLogo
            visible: root.rightWing === 6 && root.logoTint === 0 && !root.tireOnShelf
            source: root.rightWing === 6 ? root.wingLogoFile : ""
            // chosen file missing / unreadable: fall back to the default image (deferred
            // one tick, because changing the source from inside this handler would loop)
            onStatusChanged: if (status === Image.Error && root.wingLogoName !== "" && !root.wingLogoMissing) logoFallback.restart()
            Timer { id: logoFallback; interval: 0; repeat: false; onTriggered: root.wingLogoMissing = true }
            x: 672; y: 308; width: 100; height: 58      // right shelf, beside the lower panel
            fillMode: Image.PreserveAspectFit
            smooth: true; mipmap: true; antialiasing: true
            opacity: root.intro
        }
        ShaderEffect {   // tinted copy: the image's alpha filled with one color (core QtQuick, no GraphicalEffects)
            visible: root.rightWing === 6 && root.logoTint !== 0 && wingLogo.status === Image.Ready && !root.tireOnShelf
            width: wingLogo.paintedWidth; height: wingLogo.paintedHeight
            x: wingLogo.x + (wingLogo.width - width) / 2; y: wingLogo.y + (wingLogo.height - height) / 2
            opacity: root.intro
            property variant src: wingLogo
            property color tint: root.logoTint === 2 ? root.accent : root.fg
            fragmentShader: "
                varying highp vec2 qt_TexCoord0;
                uniform sampler2D src;
                uniform lowp vec4 tint;
                uniform lowp float qt_Opacity;
                void main() {
                    lowp float a = texture2D(src, qt_TexCoord0).a;
                    gl_FragColor = vec4(tint.rgb * a, a) * qt_Opacity;
                }"
        }

        // ===== the four gauges, as cells on the face beside the gear (slide in on power-up) =====
        Repeater {
            model: [
                { kind: "oilpress", bx: 182, by: 194 },
                { kind: "oiltemp",  bx: 182, by: 248 },
                { kind: "afr",      bx: 484, by: 194 },
                { kind: "coolant",  bx: 484, by: 248 }
            ]
            delegate: Item {
                id: cell
                readonly property string kind: modelData.kind
                width: 134; height: 50
                property bool   isRight: modelData.bx > 400
                x: modelData.bx + (isRight ? 1 : -1) * (1 - root.intro) * 110
                y: modelData.by
                opacity: root.intro * (1 - 0.30 * root.raceAmt)
                scale: 1 - 0.14 * root.raceAmt                       // RACE mode: shrink toward the screen edge
                transformOrigin: isRight ? Item.Right : Item.Left
                readonly property bool coldTag: modelData.kind === "oiltemp" && root.coldActive
                visible: root.selfTest || (root.gaugeShown(modelData.kind) && !root.peakOccupies(modelData.kind) && !root.tireOccupies(modelData.kind))
                property bool   warn:    !root.selfTest && root.gaugeWarn(modelData.kind)
                // engine-damage criticals flash (low oil pressure / coolant overtemp)
                property bool   critical: !root.selfTest
                                      && ((modelData.kind === "oilpress" && root.engRun && root.oilPressShown <= root.oilPressLow)
                                       || (modelData.kind === "coolant"  && root.watertemp >= root.coolantHigh))
                property real   frac:    root.selfTest ? (root.sweepFrac * (1 - root.settle) + root.gaugeFrac(modelData.kind) * root.settle) : root.gaugeFrac(modelData.kind)
                property string valStr:  root.gaugeVal(modelData.kind)
                property string unitStr: root.gaugeUnit(modelData.kind)

                // ---- label + value on top, then a
                //      row of blocks that fills from the left and grows taller
                readonly property int nBars: 12
                readonly property int litBars: frac > 0 ? Math.max(1, Math.round(frac * nBars)) : 0
                Item {
                    anchors.fill: parent
                    Rectangle {   // dark backing so the cell reads over the horizon glow
                        anchors.fill: parent; radius: 5
                        color: "#e60c100e"
                        border.width: 1; border.color: cell.warn ? "#ff4a4a" : "#40dbeee4"
                    }
                    Rectangle {   // red wash that pulses while a critical is active
                        anchors.fill: parent; radius: 5; color: "#ff2a2a"
                        opacity: (cell.critical && root.blinkOn) ? 0.30 : 0
                        Behavior on opacity { NumberAnimation { duration: 260 } }
                        visible: opacity > 0.01
                    }
                    Text {   // label
                        text: cell.coldTag ? "OIL COLD" : root.gaugeLabel(modelData.kind)
                        color: cell.warn ? root.redSoft : (cell.coldTag ? "#5ab0ff" : root.accent)
                        font.family: root.menuFont; font.bold: true; font.pixelSize: 9
                        x: 6; y: 5
                    }
                    Text {   // value
                        id: gVal
                        text: cell.valStr
                        color: cell.warn ? "#ff5050" : root.fg
                        font.family: root.menuFont; font.bold: true; font.pixelSize: 20
                        x: (gUnit.visible ? gUnit.x - 3 : parent.width - 6) - width; y: 3
                    }
                    Text {   // unit
                        id: gUnit
                        visible: cell.unitStr !== ""
                        text: cell.unitStr; color: root.fgDim
                        font.family: root.menuFont; font.bold: true; font.pixelSize: 10
                        x: parent.width - 6 - width; y: 12
                    }
                    Repeater {
                        model: cell.nBars
                        Rectangle {
                            readonly property bool lit: index < cell.litBars
                            width: 7; height: 6 + 10 * index / (cell.nBars - 1)
                            x: 6 + index * 10.4; y: 45 - height
                            color: lit ? (cell.warn ? "#ff3b30" : root.fillCol) : "transparent"
                            border.width: lit ? 0 : 1
                            border.color: "#66dbeee4"
                        }
                    }
                }

            }
        }

        // ===== speed streaks: lines in the wings that lengthen with road speed =====
        Repeater {
            model: 8
            Rectangle {
                readonly property bool rhs:   index >= 4
                readonly property int  i:     index % 4
                readonly property real frac:  Math.max(0, Math.min(1, root.speed / 240))
                height: 2; antialiasing: true
                width: frac * 18 * (1 - i * 0.2)
                Behavior on width { SmoothedAnimation { velocity: 140 } }
                color: (i % 2) ? root.faceGreen : root.faceInk
                opacity: (root.fxStreaks && width > 2) ? (0.22 + 0.5 * frac) * root.intro : 0
                visible: opacity > 0.01
                x: rhs ? 468 : 332 - width
                y: 242 + i * 6
                transformOrigin: rhs ? Item.Left : Item.Right
                rotation: rhs ? 16 : -16
            }
        }

        // ===== accel / brake bar: center-out, right = accelerating, red left = braking
        //       (along the bottom of the face's lower panel, under the big readout) =====
        Item {
            visible: root.fxAccel && !root.selfTest
            opacity: root.intro
            Rectangle { x: 340; y: 394; width: 120; height: 6; color: "#101010" }
            Rectangle {
                y: 395; height: 4
                width: Math.min(60, Math.abs(root.accelG) * 60)
                Behavior on width { SmoothedAnimation { velocity: 400 } }
                x: root.accelG >= 0 ? 400 : 400 - width
                color: root.accelG >= 0 ? root.fillCol : "#ff3b30"
            }
            Rectangle { x: 399; y: 392; width: 2; height: 10; color: root.faceInk }
        }

        // ===== critical warning banner (slides in from the left, holds, slides out) =====
        Item {
            x: root.bannerX; y: 298; width: 800; height: 62
            visible: bannerAnim.running
            Rectangle { anchors.fill: parent; color: "#e6c01010" }
            Rectangle { width: parent.width; height: 3; color: "#ffffff" }
            Rectangle { width: parent.width; height: 3; y: parent.height - 3; color: "#ffffff" }
            Text {
                anchors.centerIn: parent
                text: "\u26A0  " + root.bannerText + "  \u26A0"
                color: root.blinkOn ? "#ffffff" : "#ffd0d0"
                font.family: root.menuFont; font.bold: true; font.pixelSize: 32; font.letterSpacing: 3
            }
        }

        // ===== PEAK card (takes over a corner slot when SHOW PEAK GAUGE is on) =====
        Item {
            id: peakCard
            // Same footprint and backing as the gauge cell it replaces (134 x 50), laid
            // out at native size: up to 3 metrics as one column of large rows beside the
            // PEAK label; 4 to 6 metrics as two columns under it.
            x: root.peakX; y: root.peakY; width: 134; height: 50
            visible: root.showPeak && !root.peakBlockedByTires && !root.selfTest    // self-test runs the gauge sweep in this slot; PEAK takes over after
            readonly property int  n:      Math.max(1, root.peakRows.length)
            readonly property bool two:    n > 3
            readonly property int  perCol: two ? Math.ceil(n / 2) : n
            readonly property real rowH:   two ? 30 / perCol : 42 / n
            Rectangle {
                anchors.fill: parent; radius: 5
                color: "#e60c100e"; border.width: 1; border.color: "#40dbeee4"
            }
            Text {
                text: "PEAK"; color: root.accent
                font.family: root.menuFont; font.bold: true; font.pixelSize: 9
                x: 6; y: 5
            }
            Repeater {
                model: root.peakRows
                delegate: Item {
                    x: peakCard.two ? 6 + Math.floor(index / peakCard.perCol) * 63 : 40
                    y: (peakCard.two ? 17 : 4) + (index % peakCard.perCol) * peakCard.rowH
                    width: peakCard.two ? 59 : 88; height: peakCard.rowH
                    Text {
                        text: modelData.label; color: root.fgDim
                        font.family: root.menuFont; font.bold: true
                        font.pixelSize: Math.max(7, Math.min(10, peakCard.rowH - 3))
                        anchors.left: parent.left; anchors.verticalCenter: parent.verticalCenter
                        width: peakCard.two ? 22 : 30; fontSizeMode: Text.HorizontalFit; minimumPixelSize: 6
                    }
                    Text {
                        // two-column mode has no room for units: the row label says what it is
                        text: peakCard.two ? modelData.text.replace(/\s*(°[CF]|[A-Za-z]+)$/, "") : modelData.text
                        color: root.fg
                        font.family: root.menuFont; font.bold: true
                        font.pixelSize: Math.max(8, Math.min(20, peakCard.rowH - 1))
                        anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                        horizontalAlignment: Text.AlignRight; width: peakCard.two ? 37 : 56
                        fontSizeMode: Text.HorizontalFit; minimumPixelSize: 7
                    }
                }
            }
        }

        // ===== TIRES card (TPMS) =====
        // GTDash's card in two sizes: 134 x 50 in a gauge cell (like the PEAK card), or
        // 124 x 66 on the right shelf above the fuel bar, where it takes the place of
        // the RIGHT WING slot and the text is larger (TIRE POSITION = SHELF). A top-down
        // car, a tire at each corner, pressure with the temperature under it beside
        // each tire. Tire color by temperature: accent cold, green in the window,
        // orange hot (dimmed while last-known); gray = sensor not heard, flashing red =
        // pressure alarm, yellow edge + a small battery icon = sensor battery low. The
        // car outline flashes amber on the IC7 TPMS warning.
        Item {
            id: tireCard
            readonly property bool big: root.tirePosition === 5
            readonly property int  colW: big ? 43 : 46          // width of each text column
            readonly property int  carX: big ? 54 : 60
            readonly property int  carW: big ? 16 : 14
            readonly property int  tireW: big ? 7 : 5
            x: root.tireX; y: root.tireY; width: big ? 124 : 134; height: big ? 66 : 50
            visible: root.showTires && !root.selfTest
            Rectangle {   // backing (the shelf is black already)
                visible: !tireCard.big
                anchors.fill: parent; radius: 5
                color: "#e60c100e"; border.width: 1; border.color: "#40dbeee4"
            }
            Text {   // pressure unit over the car ("NO TPMS" while there is no data)
                text: !root.tpmsLive ? "NO TPMS" : (root.tireBar ? "BAR" : "PSI")
                color: root.tpmsLive ? root.fgDim : root.gray(110)
                font.family: root.menuFont; font.bold: true
                font.pixelSize: (root.tpmsLive ? 7 : 6) + (tireCard.big ? 1 : 0)      // "NO TPMS" has to fit between the two top readings
                x: tireCard.width / 2 - width / 2; y: 2
            }
            Rectangle {   // car body
                x: tireCard.carX; y: tireCard.big ? 14 : 12; width: tireCard.carW; height: tireCard.big ? 48 : 35; radius: 5
                color: "#141a17"
                border.color: (root.tpmsLive && root.tp.warning && root.blinkOn) ? "#ffaa00" : "#5a6a62"
                border.width: 1.5
                Rectangle { x: 3; y: parent.height * 0.20; width: parent.width - 6; height: parent.height * 0.15; radius: 1; color: "#2c3832" }   // windscreen
                Rectangle { x: 3; y: parent.height * 0.74; width: parent.width - 6; height: parent.height * 0.11; radius: 1; color: "#222b27" }   // rear screen
            }
            Repeater {
                model: 4
                Item {
                    readonly property bool isRight: index % 2 === 1
                    readonly property bool isRear:  index >= 2
                    readonly property int  st:  root.tireArr("statuses", index, 0)
                    readonly property bool alarm: root.tpmsLive && root.tireArr("alarms", index, 0) > 0
                    readonly property bool lowBatt: root.tpmsLive && root.tireLowBatt(index)
                    readonly property bool hasP: root.tpmsLive && root.tireArr("pressures", index, -1) >= 0
                    readonly property int  band: hasP ? root.tireTempBand(index) : 0
                    readonly property color tempCol: band < 0 ? root.accent : (band > 0 ? root.tireColHot : root.tireColOk)
                    readonly property color stateCol:
                        !root.tpmsLive ? "#2a302d"
                        : alarm        ? "#ff3344"
                        : st === 3     ? "#5a6660"
                        : !hasP        ? "#2a302d"
                        :                tempCol
                    readonly property color textCol:
                        alarm ? "#ff5050" : (st === 3 ? "#7a8a82" : (st === 1 ? root.fgDim : root.fg))
                    // text column: left of the car for the left tires, right of it for the right ones
                    readonly property real colX: isRight ? (tireCard.width - tireCard.colW - (tireCard.big ? 0 : 4)) : (tireCard.big ? 0 : 4)
                    Rectangle {   // tire
                        x: parent.isRight ? (tireCard.carX + tireCard.carW + 1) : (tireCard.carX - tireCard.tireW - 1)
                        y: tireCard.big ? (parent.isRear ? 43 : 17) : (parent.isRear ? 33 : 14)
                        width: tireCard.tireW; height: tireCard.big ? 16 : 12; radius: 1.5
                        color: parent.stateCol
                        border.color: parent.lowBatt ? "#ffcc00" : "transparent"
                        border.width: parent.lowBatt ? 1 : 0
                        opacity: (parent.alarm && !root.blinkOn) ? 0.35 : ((parent.st === 1 && !parent.alarm) ? 0.55 : 1.0)
                    }
                    Text {   // pressure
                        x: parent.colX; width: tireCard.colW
                        y: tireCard.big ? (parent.isRear ? 33 : 2) : (parent.isRear ? 24 : 1)
                        horizontalAlignment: parent.isRight ? Text.AlignLeft : Text.AlignRight
                        text: root.tirePressText(index)
                        color: parent.hasP ? parent.textCol : root.gray(110)
                        font.family: root.menuFont; font.bold: true; font.pixelSize: tireCard.big ? 18 : 14
                    }
                    Text {   // temperature
                        x: parent.colX; width: tireCard.colW
                        y: tireCard.big ? (parent.isRear ? 53 : 22) : (parent.isRear ? 39 : 16)
                        horizontalAlignment: parent.isRight ? Text.AlignLeft : Text.AlignRight
                        text: root.tireTempText(index)
                        color: parent.alarm ? "#ff7777" : (parent.st === 3 ? "#7a8a82"
                               : (parent.band < 0 ? root.accent : (parent.band > 0 ? "#ffaa44" : root.fgDim)))
                        font.family: root.menuFont; font.bold: true; font.pixelSize: tireCard.big ? 11 : 9
                    }
                    Item {   // low sensor battery: a small yellow battery at the outer end of the temperature line
                        visible: parent.lowBatt
                        x: parent.isRight ? (tireCard.width - 13 - (tireCard.big ? 0 : 3)) : (tireCard.big ? 1 : 5)
                        y: tireCard.big ? (parent.isRear ? 57 : 26) : (parent.isRear ? 42 : 19)
                        Rectangle { width: 10; height: 6; radius: 1; color: "transparent"; border.width: 1; border.color: "#ffcc00" }   // body
                        Rectangle { x: 10; y: 2; width: 1.5; height: 2; color: "#ffcc00" }                                              // terminal
                        Rectangle { x: 2; y: 2; width: 2; height: 2; color: "#ffcc00" }                                                 // one bar left
                    }
                }
            }
        }

        // ===== battery readout (bottom bar, left) =====
        Item {
            id: bat
            property bool  warn: root.batteryShown < root.batteryLow || root.batteryShown > root.batteryHigh
            property color col:  (!root.selfTest && warn) ? "#ff5050" : root.accent
            readonly property real realLvl: Math.max(0, Math.min(1, (root.batteryShown - root.batteryLow)
                                 / Math.max(0.1, root.batteryHigh - root.batteryLow)))
            property real  lvl:  root.selfTest ? (root.sweepFrac * (1 - root.settle) + realLvl * root.settle) : realLvl
            Rectangle { x: 18; y: 378; width: 30; height: 20; color: "transparent"
                        border.color: bat.col; border.width: 2 }           // body
            Rectangle { x: 48; y: 384; width: 3;  height: 8;  color: bat.col }   // nub
            Rectangle { x: 20; y: 380; width: 26 * bat.lvl; height: 16; color: bat.col }  // level
            Text {
                id: vText
                text: root.batteryShown.toFixed(1) + "V"
                color: (!root.selfTest && bat.warn) ? root.redSoft : root.fg
                font.family: root.menuFont; font.bold: true; font.italic: true; font.pixelSize: 28
                x: 62; y: 387 - height / 2 - 3
            }
            Image {   // SERVICE wrench, right of the voltage. Hidden (not dimmed)
                      // unless the SERVICE bit (0x400000) is tripped.
                visible: root.selfTest || (root.inputs & 0x400000) !== 0
                source: "assets/service.png"
                height: 26
                width: implicitHeight > 0 ? 26 * implicitWidth / implicitHeight : 22
                fillMode: Image.PreserveAspectFit; smooth: true; antialiasing: true
                x: vText.x + vText.width + 16
                y: 388 - height / 2
            }
        }

        // ===== fuel bar (bottom bar, right): 12 segments =====
        Rectangle { x: 622; y: 378; width: 160; height: 20; color: root.gray(10) }   // track bg
        Repeater {
            model: 12
            delegate: Rectangle {
                x: 625 + index * 13; y: 381; width: 10; height: 14
                readonly property bool low: !root.selfTest && root.fuelLevel < root.fuelLow
                color: (index < Math.round(root.fuelBarFrac * 12))
                       ? (low ? "#ff4444" : root.fillCol)
                       : root.gray(18)
                opacity: (low && !root.blinkOn && index < Math.round(root.fuelBarFrac * 12)) ? 0.45 : 1   // low fuel pulses
                Behavior on opacity { NumberAnimation { duration: 260 } }
            }
        }

        // ===== odo / trip: in the two black tabs of the artwork, left and right of the unit label =====
        Text {
            text: "ODO " + Math.floor(root.odoTenths / 10 + 1e-6) + root.distUnit      // whole units, rounded down
            color: root.fg2; font.family: root.menuFont; font.bold: true; font.pixelSize: 12
            x: 172; width: 112; horizontalAlignment: Text.AlignHCenter
            fontSizeMode: Text.HorizontalFit; minimumPixelSize: 8
            height: 22; verticalAlignment: Text.AlignVCenter; y: 307
        }
        Text {
            text: "TRIP " + (root.tripTenths / 10).toFixed(1) + root.distUnit
            color: root.fg2; font.family: root.menuFont; font.bold: true; font.pixelSize: 12
            x: 516; width: 112; horizontalAlignment: Text.AlignHCenter
            fontSizeMode: Text.HorizontalFit; minimumPixelSize: 8
            height: 22; verticalAlignment: Text.AlignVCenter; y: 307
        }
    }


    // ====================================================================
    //  TELLTALES — icon set (assets/*.png), lit from inputsdata bits
    // ====================================================================
    Timer { interval: 420; repeat: true; running: true
            onTriggered: root.blinkOn = !root.blinkOn }
    // Battery readout debounce: raw volts jitter ~0.02 V and flip the shown tenth
    // (14.1<->14.2) every frame, reading as flicker. Only move the displayed value
    // once the live reading has drifted clearly past it (0.08 V deadband), sampled
    // a few times a second.
    Timer {
        interval: 400; repeat: true; running: true
        onTriggered: {
            if (root.batteryShown === 0 || Math.abs(root.battery - root.batteryShown) >= 0.08)
                root.batteryShown = root.battery;
        }
    }

    Image {   // fuel pump icon: white (fuel.png) normally, red warning
              // (fuel_level_warning.png) once the level drops below FUEL LOW
        source: root.fuelLevel < root.fuelLow ? "assets/fuel_level_warning.png" : "assets/fuel.png"
        x: 590; y: 366 + 22 - height/2; height: 20
        fillMode: Image.PreserveAspectFit; smooth: true
        opacity: root.fuelLevel < root.fuelLow ? 1.0 : 0.85
    }

    Row {   // telltale row
        x: 28; y: 417; spacing: 12
        Repeater {
            model: [
                { src: "high_beam",            bit: 0x10 },
                { src: "sidelight",            bit: 0x800 },     // sidelights (green)
                { src: "rear_fog",             bit: 0x08 },      // rear fog (amber)
                { src: "brake_warning",        bit: 0x8000100 },   // brake | handbrake
                { src: "oil_pressure_warning", bit: 0x200 },
                { src: "battery_warning",      bit: 0x02 },
                { src: "seatbelt_warning",     bit: 0x400 },
                { src: "abs_warning",          bit: 0x20000 },
                { src: "tc_warning",           bit: 0x10000 },    // traction control (amber)
                { src: "mil_warning",          bit: 0x40000 },
                { src: "airbag_warning",       bit: 0x8000 },
                { src: "door_open",            bit: 0x4000 }
            ]
            Item {
                id: ttCell
                height: 26
                width: ttImg.width
                readonly property bool isTc:  modelData.src === "tc_warning"
                readonly property bool tcOff: (root.inputs & 0x10000000) !== 0   // TC OFF bit
                Image {
                    id: ttImg
                    source: "assets/" + modelData.src + ".png"
                    height: 26
                    // Size to the glyph's true width (capped at 40) so the Row
                    // gives every icon the same 12px gap.
                    width: Math.min(40, implicitHeight > 0 ? 26 * implicitWidth / implicitHeight : 36)
                    fillMode: Image.PreserveAspectFit
                    smooth: true; antialiasing: true
                    // lit when its bit is set; the TC symbol also lights when TC
                    // is switched OFF, so the OFF tag sits on a lit icon
                    opacity: (root.selfTest || (root.inputs & modelData.bit) || (ttCell.isTc && ttCell.tcOff)) ? 1.0 : 0.22
                    Behavior on opacity { NumberAnimation { duration: 160 } }
                }
                Rectangle {   // dark backing so "OFF" reads over the amber symbol
                    visible: ttCell.isTc && ttCell.tcOff
                    anchors.centerIn: ttImg
                    width: offTxt.implicitWidth + 4; height: offTxt.implicitHeight + 1; radius: 2
                    color: "#000000"; opacity: 0.6
                }
                Text {   // small "OFF" across the traction icon when TC is disabled
                    id: offTxt
                    visible: ttCell.isTc && ttCell.tcOff
                    anchors.centerIn: ttImg
                    text: "OFF"; color: "#ffffff"
                    font.family: root.menuFont; font.bold: true; font.pixelSize: 9
                }
            }
        }
    }

    // ECU ASCII status line (CAN canasciidata), lower-left below the telltales.
    // This is a cycling status line: the ECU rotates DISTINCT messages through it
    // (FAULT, TPMS, LTC, SLIP%, ...) and also flashes misaligned fragments
    // ("AULT FAULT"), lone partials ("LT", single letters) and empty pulses.
    // Pipeline: (1) canAsciiStr collapses each value's own repetition/partials;
    // (2) a 120 ms settle accepts a value only after it holds steady that long, so
    // single-frame blips never reach the screen while a message the ECU rests on
    // shows. Each settled message REPLACES the previous (no accumulation). An empty
    // value arms a 3 s timer; 3 s of continuous quiet blanks the line.
    // (3) Nuisance pattern: "TPMS" followed by a (repeating) "FAULT" is ONE occurrence
    // -- the FAULT keeps re-showing until the next TPMS. Occurrences are tallied
    // cumulatively (repeats or other text in between do NOT reset the count). After
    // canAsciiSuppressAfter occurrences this power cycle, the whole TPMS fault latches
    // off: the "TPMS" and the FAULTs that belong to it (the repeating "FAULT FAULT")
    // stop showing for the session. A FAULT that is NOT in a TPMS-fault context (no
    // preceding TPMS, or after other text such as "OIL FAULT" / "LTC") still shows.
    // Latch lives in memory only -> a power cycle restores it.
    Text {
        id: canAsciiText
        property string pending: root.canAsciiStr    // latest collapsed value
        property int canAsciiPairs: 0                 // TPMS->FAULT occurrences this power cycle (cumulative)
        property bool canAsciiAwaitFault: false       // last settled message was TPMS (next FAULT counts once)
        property bool canAsciiInFault: false          // inside a TPMS-fault context (its FAULTs repeat)
        property bool canAsciiHushed: false           // TPMS fault latched off for the session
        readonly property int canAsciiSuppressAfter: 5  // hush after this many TPMS->FAULT occurrences (0 = never)
        readonly property int canAsciiDwellMs: 900      // min ms a committed message holds before a non-higher-severity one may replace it
        onPendingChanged: canAsciiSettle.restart()    // debounce: ignore sub-120 ms blips
        visible: text.length > 0
        text: ""
        x: 28; y: 448
        width: 580; elide: Text.ElideRight
        color: "#ffcf6b"                              // amber ECU message
        font.family: root.menuFont; font.bold: true; font.pixelSize: 16
        Timer {
            id: canAsciiSettle
            interval: 120; repeat: false
            onTriggered: {
                var c = canAsciiText.pending;
                if (!c) {
                    canAsciiClearTimer.restart();             // empty -> arm blank
                } else {
                    var show = c;
                    if (c === "TPMS") {
                        if (canAsciiText.canAsciiSuppressAfter > 0
                            && canAsciiText.canAsciiPairs >= canAsciiText.canAsciiSuppressAfter)
                            canAsciiText.canAsciiHushed = true;          // enough occurrences -> latch off
                        canAsciiText.canAsciiAwaitFault = true;          // a FAULT may follow
                        canAsciiText.canAsciiInFault = true;             // entering the TPMS-fault context
                        if (canAsciiText.canAsciiHushed) show = "";
                    } else if (c === "FAULT") {
                        if (canAsciiText.canAsciiAwaitFault) {           // first FAULT after a TPMS = one occurrence
                            canAsciiText.canAsciiAwaitFault = false;
                            if (!canAsciiText.canAsciiHushed) canAsciiText.canAsciiPairs += 1;
                        }
                        if (canAsciiText.canAsciiHushed && canAsciiText.canAsciiInFault) show = "";   // hush repeating TPMS-fault FAULT
                        // a FAULT outside a TPMS-fault context keeps showing
                    } else {
                        canAsciiText.canAsciiAwaitFault = false;
                        canAsciiText.canAsciiInFault = false;            // other text ends the TPMS-fault context
                    }
                    // If the new value is just a space-stripped rotation of what is
                    // already on screen (host re-sent a no-separator repeat that the
                    // collapse reordered, e.g. "7% Slip" -> "Slip7%"), keep the version
                    // already shown rather than swapping to the reordered one.
                    if (show && canAsciiText.text && show !== canAsciiText.text
                        && root.canAsciiSameRotation(show, canAsciiText.text)) show = canAsciiText.text;
                    // Min on-screen dwell + severity hold (one gate). A fault-class
                    // message (sev 2) interrupts at once -- whether it replaces info
                    // or another fault -- so the TPMS/FAULT path is unchanged. Anything
                    // else (info) waits until the showing message has had its dwell, so
                    // a fast ECU rotation stays readable. Severity is only info=1 /
                    // fault=2 here, so "interrupt" reduces to "candidate is a fault".
                    // canAsciiDwell fires at dwell-end and re-runs this settle.
                    if (show && canAsciiText.text && show !== canAsciiText.text
                        && root.canAsciiSeverity(show) !== 2 && canAsciiDwell.running)
                        return;                              // hold current message through its dwell
                    canAsciiClearTimer.stop();
                    if (show !== canAsciiText.text) {
                        canAsciiText.text = show;
                        if (show) canAsciiDwell.restart(); else canAsciiDwell.stop();
                    }
                }
            }
        }
        Timer {
            id: canAsciiClearTimer
            interval: 3000; repeat: false
            onTriggered: { canAsciiText.text = ""; canAsciiText.canAsciiAwaitFault = false; canAsciiText.canAsciiInFault = false; }   // quiet ends the context
        }
        Timer {                                          // minimum on-screen dwell for a committed message
            id: canAsciiDwell
            interval: canAsciiText.canAsciiDwellMs; repeat: false
            onTriggered: canAsciiSettle.restart()        // re-evaluate the latest pending now the dwell elapsed
        }
    }

    Rectangle {   // RACE MODE button
        x: 636; y: 414; width: 72; height: 32; radius: 5
        visible: root.showModeButtons
        color: root.tRace ? "#2a1414" : root.gray(8)
        border.color: root.tRace ? "#ff5555" : root.gray(29); border.width: 1
        Column {
            anchors.centerIn: parent; spacing: 0
            Text { text: "RACE"; anchors.horizontalCenter: parent.horizontalCenter
                   color: root.tRace ? "#ff6666" : root.fgDim; font.family: root.menuFont; font.bold: true; font.pixelSize: 13 }
            Text { text: "MODE"; anchors.horizontalCenter: parent.horizontalCenter
                   color: root.tRace ? "#ff6666" : root.fgDim; font.family: root.menuFont; font.pixelSize: 8 }
        }
    }

    Rectangle {   // SPORT MODE button (inputsdata 0x1000000)
        x: 714; y: 414; width: 72; height: 32; radius: 5
        visible: root.showModeButtons
        color: root.tSport ? "#2a2608" : root.gray(8)
        border.color: root.tSport ? root.accent : root.gray(29); border.width: 1
        Column {
            anchors.centerIn: parent; spacing: 0
            Text { text: "SPORT"; anchors.horizontalCenter: parent.horizontalCenter
                   color: root.tSport ? root.accent : root.fgDim; font.family: root.menuFont; font.bold: true; font.pixelSize: 13 }
            Text { text: "MODE"; anchors.horizontalCenter: parent.horizontalCenter
                   color: root.tSport ? root.accent : root.fgDim; font.family: root.menuFont; font.pixelSize: 8 }
        }
    }

    Image {   // left indicator (mirrors the flasher relay)
        source: "assets/left_indicator.png"
        x: 33; y: 43; height: 56; fillMode: Image.PreserveAspectFit
        smooth: true
        visible: root.tLeftActive
    }
    Image {   // right indicator
        source: "assets/right_indicator.png"
        x: 715; y: 43; height: 56; fillMode: Image.PreserveAspectFit
        smooth: true
        visible: root.tRightActive
    }
    // ---- screen-edge shift strobe (FX: EDGE SHIFT FLASH): accent bars down both
    //      edges that flash at the shift point — readable in peripheral vision
    Repeater {
        model: [ { x: 0, w: 12, o: 1.0 }, { x: 12, w: 14, o: 0.45 }, { x: 788, w: 12, o: 1.0 }, { x: 774, w: 14, o: 0.45 } ]
        Rectangle {
            x: modelData.x; y: -10; width: modelData.w; height: 376      // from the top of the screen
            color: "#ff2a2a"                 // red: reads on both the yellow panel and the black
            opacity: (root.fxEdge && root.overrev && root.blinkOn) ? modelData.o : 0
            Behavior on opacity { NumberAnimation { duration: 70 } }
            visible: opacity > 0.01
        }
    }
    // ---- settings focus outline (drawn inside the dash so it shrinks with it; the
    //      border is thick because the dash is shown at 43.5 % in the settings frame)
    Rectangle {
        visible: root.focusRect !== null
        x: root.focusRect ? root.focusRect[0] : 0;     y: root.focusRect ? root.focusRect[1] : 0
        width: root.focusRect ? root.focusRect[2] : 0; height: root.focusRect ? root.focusRect[3] : 0
        color: "transparent"; radius: 10
        border.width: 6; border.color: root.fg
        opacity: root.focusPulse
    }
    }   // end dashShift
        // ---- NIGHTLIGHT dimmer: inside dashView so the live preview shows it,
        //      but outside dashShift so V-SHIFT does not move it (full coverage)
        Rectangle {
            anchors.fill: parent
            color: "#000000"
            opacity: root.nightlight / 100 * 0.7
            visible: root.nightlight > 0
        }
    }   // ---- end dashView (live-preview source) --------------------------

    // =======================================================================
    //  SETTINGS — config file, D-pad, and the scrolling menu (single file)
    // =======================================================================
    // Settings are one JSON file (as in the AgeSolo dash). Its folder is resolved at
    // startup (resolveCfgDir): v4 firmware used /opt/Garw_IC7/..., v5+ /opt/IC7/....
    property string cfgDir: "/opt/IC7/screen_configs/"
    readonly property var cfgDirs: [ "/opt/Garw_IC7/screen_configs/", "/opt/IC7/screen_configs/" ]
    FileIO {
        id: cfg
        source: root.cfgDir + "archness_config.json"
        onError: console.log("Archness FileIO: " + msg)
    }

    // Every persisted setting, by property name (the JSON key is the same name).
    readonly property var cfgKeys: [
        "rpmredline", "rpmDamp",
        "shiftG1", "shiftG2", "shiftG3", "shiftG4", "shiftG5", "shiftG6",
        "barColors", "greenFrom", "yellowFrom", "redFrom",
        "menuGrid", "red", "green", "blue", "nightlight", "vShift",
        "speedunits", "distunits", "placementSwap", "rightWing", "wingLogoName", "logoTint",
        "hideTachNums", "hideShiftLights", "showModeButtons",
        "coolantHigh", "coolantLow", "tempunits", "fuelHigh", "fuelLow", "fuelDamp",
        "oilTempHigh", "oilTempLow", "oilTempUnits", "oilPressHigh", "oilPressLow", "oilPressUnits",
        "batteryHigh", "batteryLow", "afrHigh", "afrLow", "afrSource",
        "tireShow", "tirePosition", "tirePressUnits", "tireTempUnits", "tireTempCold", "tireTempHot",
        "showPeakGauge", "peakGaugePosition", "peakShowRpm", "peakShowSpeed", "peakShowAfr",
        "peakShowOilTemp", "peakShowOilPress", "peakShowCoolant",
        "fxSeq", "fxEdge", "fxRoll", "fxBloom", "fxLimiter", "fxLaunch", "launchRpm",
        "fxAccel", "fxStreaks", "fxBest", "fxRace", "fxBanner", "fxCold", "fxShutdown"
    ]

    // IC7 FileIO READ CONTRACT (verified on hardware): the reader returns ONE line
    // per open, and only the FIRST readopenfile() after each open works; the index
    // selects the line. So re-open before every single line.
    function readLines(f, maxLines) {
        var out = [];
        for (var i = 0; i < maxLines; i++) {
            var ln = "";
            try { f.openforreading(); ln = f.readopenfile(i); f.close(); }
            catch (e) { console.log("Archness: read line " + i + " failed (" + e + ")"); }
            if (ln === "" || ln === undefined || ln === null) break;
            out.push(String(ln));
        }
        return out;
    }
    // Pick the folder that exists on this unit: one that already holds a config
    // wins; otherwise the first that accepts a write.
    function resolveCfgDir() {
        var i;
        for (i = 0; i < root.cfgDirs.length; i++) {
            root.cfgDir = root.cfgDirs[i];
            if (readLines(cfg, 1).length > 0) return;
        }
        for (i = 0; i < root.cfgDirs.length; i++) {
            root.cfgDir = root.cfgDirs[i];
            saveConfig();                                    // seed defaults
            if (readLines(cfg, 1).length > 0) return;        // write stuck -> folder exists
        }
        root.cfgDir = root.cfgDirs[root.cfgDirs.length - 1]; // fallback
    }
    function applyCfg(k, v) {
        if (root.cfgKeys.indexOf(k) === -1 || v === undefined || v === null || v === "") return;
        if (typeof root[k] === "string") { root[k] = String(v); return; }
        if (typeof root[k] === "boolean") root[k] = (v === true || v === 1 || v === "1" || v === "true");
        else { var n = Number(v); if (!isNaN(n)) root[k] = n; }
    }
    function sanitizeCfg() {       // keep hand-edited values inside what the dash can show
        root.fuelDamp = clamp(root.fuelDamp, 0, 20);
        root.rightWing = clamp(root.rightWing, 0, 7); root.rpmredline = clamp(root.rpmredline, 2000, root.rpmmax - 100);
        root.logoTint = clamp(root.logoTint, 0, 2); root.distunits = clamp(root.distunits, 0, 2); root.barColors = clamp(root.barColors, 0, 2);
        
        root.red = clamp(root.red, 0, 255); root.green = clamp(root.green, 0, 255); root.blue = clamp(root.blue, 0, 255);
        root.tireShow = clamp(root.tireShow, 0, 2); root.tirePosition = clamp(root.tirePosition, 1, 5); root.peakGaugePosition = clamp(root.peakGaugePosition, 1, 4);
        root.tirePressUnits = clamp(root.tirePressUnits, 0, 2); root.tireTempUnits = root.tireTempUnits === 1 ? 1 : 0;
        root.tireTempCold = clamp(root.tireTempCold, 0, 80); root.tireTempHot = clamp(root.tireTempHot, root.tireTempCold + 5, 150);
    }
    // returns "json", "none" (nothing found) or
    // "error" (JSON present but invalid: defaults kept, file NOT overwritten)
    function loadConfig() {
        var i, lines = readLines(cfg, 400);
        if (lines.length > 0) {
            try {
                var obj = JSON.parse(lines.join("\n"));
                for (i = 0; i < root.cfgKeys.length; i++)
                    if (obj.hasOwnProperty(root.cfgKeys[i])) applyCfg(root.cfgKeys[i], obj[root.cfgKeys[i]]);
                if (!obj.hasOwnProperty("barColors") && obj.hasOwnProperty("barColours")) applyCfg("barColors", obj.barColours);   // key was renamed
                sanitizeCfg();
                return "json";
            } catch (e) {
                console.log("Archness: config JSON invalid, keeping defaults and not overwriting (" + e + ")");
                return "error";
            }
        }
        return "none";
    }
    function saveConfig() {
        try {
            var obj = {};
            for (var i = 0; i < root.cfgKeys.length; i++) {
                var v = root[root.cfgKeys[i]];
                obj[root.cfgKeys[i]] = (typeof v === "number") ? Math.round(v * 100) / 100 : v;   // no 0.1+0.2 noise
            }
            cfg.open(); cfg.writetoopenfile(JSON.stringify(obj, null, 2) + "\n"); cfg.close();   // single write
        } catch (e) { console.log("Archness: could not write config (" + e + ")"); }
    }
    // First run: if no config is found, write the current defaults so the file
    // exists (FileIO does not create it on a read).
    Component.onCompleted: {
        // Tell the host firmware that warnings are handled locally, so it does
        // NOT draw its own warning-light bar over the dash. Hardware-only flag
        // (the property is absent in the desktop sim), so the write is guarded.
        if (root.d) { try { root.d.DISABLE_WARNING_OVERLAY = "YES_WARNINGS_HANDLED_LOCALLY"; } catch (e) {} }
        resolveCfgDir();         // pick /opt/Garw_IC7 vs /opt/IC7 (whichever exists on this unit)
        var how = loadConfig();
        if (how === "none") saveConfig();   // write the JSON (never over an invalid one)
        fuelDisplay = fuelNow();   // start the damped bar at the live level (no boot sweep)
        fuelFiltered = fuelDisplay;   // seed the trimmed-mean filter
        oilPressShown = oilpress;   // start oil pressure at live (boot self-test owns the boot sweep)
        bootSweep.start();    // power-on self-test sweep
        introAnim.start();    // gauges slide / fade in alongside it
        gearLast = gearLabel; maxPrev = maxTarget; shiftGear = gearpos;
    }

    // ---- D-pad (inputsdata bits via root.inputs; udp_packetdata fallback) --
    function udp()    { return (root.d && root.d.udp_packetdata !== undefined) ? root.d.udp_packetdata : 0; }
    function dUp()    { return ((root.inputs & 0x20) !== 0)       || ((udp() & 0x01) !== 0); }
    function dDown()  { return ((root.inputs & 0x2000) !== 0)     || ((udp() & 0x02) !== 0); }
    function dLeft()  { return ((root.inputs & 0x20000000) !== 0) || ((udp() & 0x04) !== 0); }
    function dRight() { return ((root.inputs & 0x40000000) !== 0) || ((udp() & 0x08) !== 0); }

    // ---- menu model --------------------------------------------------------
    property bool menuOpen: false
    property int  settingsRev: 0      // bumped on every value change -> menu value text re-reads
    property bool pUp: false
    property bool pDown: false
    property bool pLeft: false
    property bool pRight: false

    // The menu's groups and rows: {k: key, label: text}. A row's value, limits,
    // help and visibility come from valueText / applyKey / helpText / rowHidden.
    readonly property var menuGroups: [
        { name: "Engine", rows: [
            { k: "shift",  label: "Shift rpm" },
            { k: "rdamp",  label: "Rpm damping" },    { k: "bcol",   label: "Bar colors" },
            { k: "gfrom",  label: "Green from" },     { k: "yfrom",  label: "Yellow from" },
            { k: "rfrom",  label: "Red from" } ] },
        { name: "Shift by gear", rows: [
            { k: "sg1", label: "1st gear" }, { k: "sg2", label: "2nd gear" }, { k: "sg3", label: "3rd gear" },
            { k: "sg4", label: "4th gear" }, { k: "sg5", label: "5th gear" }, { k: "sg6", label: "6th gear" } ] },
        { name: "Display", rows: [
            { k: "red",    label: "Accent red" },     { k: "green",  label: "Accent green" },
            { k: "blue",   label: "Accent blue" },
            { k: "night",  label: "Nightlight" },     { k: "vshift", label: "V-shift" },
            { k: "mgrid",  label: "Menu grid" } ] },
        { name: "Layout", rows: [
            { k: "speed",  label: "Speed unit" },     { k: "dist",   label: "Dist unit" },
            { k: "swap",   label: "Rpm/speed swap" }, { k: "rwing",  label: "Right wing" },
            { k: "lfile",  label: "Logo file" },
            { k: "ltint",  label: "Logo tint" },      { k: "htn",    label: "Hide tach nums" },
            { k: "hsl",    label: "Hide shift lights" }, { k: "mbtn", label: "Mode buttons" } ] },
        { name: "Coolant & fuel", rows: [
            { k: "cun",    label: "Coolant unit" },   { k: "chi",    label: "Coolant high" },
            { k: "clo",    label: "Coolant low" },    { k: "fhi",    label: "Fuel high" },
            { k: "flo",    label: "Fuel low" },       { k: "fdmp",   label: "Fuel damp" } ] },
        { name: "Oil", rows: [
            { k: "otun",   label: "Temp unit" },      { k: "othi",   label: "Temp high" },
            { k: "otlo",   label: "Temp low" },       { k: "opun",   label: "Press unit" },
            { k: "ophi",   label: "Press high" },     { k: "oplo",   label: "Press low" } ] },
        { name: "Battery & AFR", rows: [
            { k: "bhi",    label: "Battery high" },   { k: "blo",    label: "Battery low" },
            { k: "asrc",   label: "AFR source" },     { k: "ahi",    label: "AFR high" },
            { k: "alo",    label: "AFR low" } ] },
        { name: "Peak card", rows: [
            { k: "pkon",   label: "Show" },           { k: "pkpos",  label: "Position" },
            { k: "pkrpm",  label: "Rpm" },            { k: "pkspd",  label: "Speed" },
            { k: "pkafr",  label: "AFR" },            { k: "pkotm",  label: "Oil temp" },
            { k: "pkopr",  label: "Oil press" },      { k: "pkcol",  label: "Coolant" },
            { k: "pkrst",  label: "Reset peaks" } ] },
        { name: "Tires", rows: [
            { k: "tron",   label: "Show" },           { k: "trpos",  label: "Position" },
            { k: "trpu",   label: "Press unit" },     { k: "trtu",   label: "Temp unit" },
            { k: "trcold", label: "Temp cold" },      { k: "trhot",  label: "Temp hot" } ] },
        { name: "FX shift", rows: [
            { k: "fxSeq",     label: "Seq shift lights" }, { k: "fxEdge",    label: "Edge flash" },
            { k: "fxRoll",    label: "Gear slide" },        { k: "fxBloom",   label: "Redline bloom" },
            { k: "fxLimiter", label: "Limiter stutter" },  { k: "fxLaunch",  label: "Launch mode" },
            { k: "lrpm",      label: "Launch rpm" } ] },
        { name: "FX drive", rows: [
            { k: "fxAccel",   label: "Accel/brake bar" },  { k: "fxStreaks", label: "Speed streaks" },
            { k: "fxBest",    label: "New-best flash" },   { k: "fxRace",    label: "Race takeover" },
            { k: "fxBanner",  label: "Warning banner" },   { k: "fxCold",    label: "Cold rev limit" },
            { k: "fxShutdown", label: "Shutdown sweep" } ] },
        { name: "Save & Exit", action: true, glyph: "\u25CB", rows: [] }
    ]
    // the PEAK: * picker rows appear only while SHOW PEAK GAUGE is on
    readonly property var peakItemKeys: ["pkrpm","pkspd","pkafr","pkotm","pkopr","pkcol","pkrst"]
    // a PEAK: * picker row is collapsed and skipped while SHOW PEAK GAUGE is off,
    // without changing the model identity (which would reset the selector to top)
    // the GREEN/YELLOW/RED FROM rows appear only while REV BAR COLORS is ZONES
    readonly property var zoneItemKeys: ["gfrom","yfrom","rfrom"]
    function rowHidden(k) { return (!showPeakGauge && peakItemKeys.indexOf(k) !== -1)
                                || (barColors !== 1 && zoneItemKeys.indexOf(k) !== -1)
                                || (!fxLaunch && k === "lrpm")
                                || (rightWing !== 6 && (k === "ltint" || k === "lfile")); }
    function isFx(k) { return k.indexOf("fx") === 0; }
    function isSg(k) { return k.length === 3 && k.indexOf("sg") === 0; }       // per-gear shift rows sg1..sg6
    readonly property var fxHelp: ({
        fxSeq:      "12 LEDs fill from both ends to the center from 82% of SHIFT RPM, then flash. Off = the three rings.",
        fxEdge:     "Accent bars down both screen edges strobe at SHIFT RPM.",
        fxRoll:     "Gear change: the next number slides in from the side and grows into place. Reverse just pops. Off = pop for every change.",
        fxBloom:    "The glow behind the bar widens and strengthens in the red zone.",
        fxLimiter:  "The last lit segments flicker when the revs reach RPM LIMIT.",
        fxLaunch:   "Stationary with revs over 2000: a target band on the bar, READY in the band, GO when you move.",
        fxAccel:    "Bar under the big readout: green right = accelerating, red left = braking (from road speed).",
        fxStreaks:  "Lines in the wings that lengthen with road speed.",
        fxBest:     "RIGHT WING max speed / max RPM count up and flash green on a new best; so does a best 0-60 time.",
        fxRace:     "RACE input on: the gauges shrink back and the gear grows.",
        fxBanner:   "Low oil pressure / coolant overtemp slide a red banner across the center for 3 s.",
        fxCold:     "Until the oil reaches OIL TEMP LOW, a blue band marks a reduced rev ceiling that rises as it warms.",
        fxShutdown: "When the engine stops, the gauges slide out and back in."
    })
    // toggles + exit aren't hold-to-ramp; everything else is.
    readonly property var noRamp: ["lfile", "mgrid", "ltint", "bcol", "rwing", "speed", "dist", "cun", "otun", "opun", "asrc", "swap", "tron", "trpos", "trpu", "trtu", "pkon", "pkpos", "pkrpm", "pkspd", "pkafr", "pkotm", "pkopr", "pkcol", "pkrst", "htn", "hsl", "mbtn", "exit"]
    function isRampable(k) { return noRamp.indexOf(k) === -1 && !isFx(k); }
    function helpText(k) {
        if (isFx(k)) return fxHelp[k];
        if (isSg(k)) return "Shift point for this gear. MAIN = use Shift rpm (Engine). When set, the shift lights and shift flash follow it in this gear and a marker shows it on the rev bar. Go below 2000 to return to MAIN.";
        switch (k) {
        case "mgrid": return "Moving tile grid behind this settings screen. OFF = plain background (lighter on the graphics chip).";
        case "lfile": return "Which image LOGO shows. DEFAULT = assets/wing_logo.png. Any PNG named wing_logo_NAME.png in the assets folder is listed here as NAME."
                             + (logoLister.status === Loader.Error ? " (This unit cannot list files, so only DEFAULT is offered.)" : "");
        case "ltint": return "Recolor the logo: OFF = as supplied, WHITE, ACCENT = accent color. For single-color logos.";
        case "lrpm": return "Center of the launch target band (\u00B1300 rpm).";
        case "rwing": return "What sits on the right shelf: 0-100 km/h (0-60 mph) timer, fuel %, max speed, max RPM, session timer, peak g, a logo image, off, or TIRES (the larger tire card; same as Tires > Position = SHELF). Picking another readout turns the tire card off (Tires > Show).";
        case "shift": return "RPM where the redline / shift lights begin. The red blocks and red numbers on the rev bar start here (at RED FROM when BAR COLORS is ZONES).";
        case "rdamp": return "Needle smoothing (1 = sharp \u2192 10 = smooth).";
        case "bcol": return "WHITE: white blocks, red at SHIFT RPM. ZONES: green, yellow, then red at the rpm set below. BLEND: green fading to white, red at SHIFT RPM.";
        case "gfrom": return "The bar is green from this rpm; below it, the accent color. 0 = green from the start.";
        case "yfrom": return "The bar turns yellow from this rpm. Set it equal to RED FROM to leave yellow out.";
        case "rfrom": return "The bar turns red from this rpm to the end of the scale.";
        case "red": case "green": case "blue": return "Accent color (0-255) for labels, outlines and this menu. Default 255/224/0 = Lotus yellow. The yellow of the face is part of the artwork.";
        case "speed": return "Units for speed. ODO / TRIP follow it while DIST UNIT is AUTO.";
        case "dist": return "Distance units for ODO / TRIP. AUTO = same as SPEED UNIT (km with KM/H, miles with MPH).";
        case "chi": return "Coolant warns above this temperature.";
        case "clo": return "Coolant shown cold below this temperature.";
        case "cun": return "Coolant temperature units.";
        case "fhi": return "Fuel sender reading for a full tank.";
        case "flo": return "Low-fuel warning below this.";
        case "fdmp": return "Smooths fuel slosh. 0 = raw, 6 = about 5 s of readings, 20 = about 16 s. Higher is steadier in long corners but slower to show a refuel or a real low level.";
        case "othi": return "Oil-temperature warning above this.";
        case "otlo": return "Oil shown cold below this temperature.";
        case "otun": return "Oil-temperature units (or OFF).";
        case "ophi": return "Oil-pressure warning above this.";
        case "oplo": return "Low oil-pressure warning below this.";
        case "opun": return "Oil-pressure units (or OFF).";
        case "bhi": return "Battery warning above this voltage.";
        case "blo": return "Battery warning below this voltage.";
        case "ahi": return "AFR warning above this (lean).";
        case "alo": return "AFR warning below this (rich).";
        case "asrc": return "AFR readout: AFR, Lambda, or OFF.";
        case "night": return "Night-time dimming level.";
        case "swap": return "Put RPM (instead of SPEED) in the big readout in the lower panel; speed moves to the left shelf.";
        case "htn": return "Hide the scale numbers on the rev bar.";
        case "hsl": return "Hide the three shift lights above the rev bar.";
        case "mbtn": return "Show the RACE / SPORT mode buttons.";
        case "tron":   return "Tire pressure / temp card. AUTO shows it only when TPMS data is available (IC7 6.03+, receiver set in the IC7 TPMS settings).";
        case "trpos":  return "Where the TIRES card goes: one of the four gauge slots (it replaces that gauge), or SHELF = larger, above the fuel bar (Layout > Right wing then reads TIRES).";
        case "trpu":   return "Tire pressure units. AUTO = the unit chosen in the IC7 Tyres settings.";
        case "trtu":   return "Tire temperature units.";
        case "trcold": return "Tires show the accent color (cold) below this, GREEN between cold and hot.";
        case "trhot":  return "Tires show ORANGE (hot) above this. Pressure alarms still flash RED.";
        case "pkon": return "Show the PEAK (session-high) card.";
        case "pkpos": return "Which gauge slot the PEAK card takes over.";
        case "pkrpm": case "pkspd": case "pkafr": case "pkotm": case "pkopr": case "pkcol":
            return "Include this reading on the PEAK card.";
        case "pkrst": return "Clear the stored session peaks.";
        case "vshift": return "Move the whole dash up / down for your seating height.";
        case "exit": return "Save all settings and close the menu.";
        }
        return "";
    }

    function clamp(v, lo, hi) { return Math.max(lo, Math.min(hi, v)); }
    // step an rpm setting by 100s and land on a whole hundred: the stored
    // value may not be one (a hand-edited or older settings file), and would otherwise keep its odd ending
    function step100(v, dir) { var n = v + dir * 100; return dir > 0 ? Math.floor(n / 100) * 100 : Math.ceil(n / 100) * 100; }

    // dir = +1 (Up) / -1 (Down). Steps / clamps are chosen per setting.
    function applyKey(k, dir) {
        if (isFx(k)) { root[k] = !root[k]; root.settingsRev += 1; return; }
        if (isSg(k)) {      // MAIN (0) -> starts from Shift rpm; stepping below 2000 returns to MAIN
            var sp = "shiftG" + k.charAt(2), sv = root[sp];
            sv = (sv <= 0) ? root.rpmredline : sv + dir * 100;
            root[sp] = (sv < 2000) ? 0 : Math.min(sv, root.rpmmax);
            root.settingsRev += 1; return;
        }
        switch (k) {
        case "lrpm":   root.launchRpm    = clamp(root.launchRpm + dir * 100, 2300, root.rpmmax - 300); break;
        case "rwing":  stepRightWing(dir); break;
        case "mgrid":  root.menuGrid     = !root.menuGrid; break;
        case "lfile":  { var ll = [""].concat(root.wingLogos), li = ll.indexOf(root.wingLogoName);
                         root.wingLogoName = ll[((li < 0 ? 0 : li) + dir + ll.length) % ll.length]; } break;
        case "ltint":  root.logoTint     = ((root.logoTint + dir) % 3 + 3) % 3; break;
        case "shift":  root.rpmredline   = clamp(step100(root.rpmredline, dir), 2000, root.rpmmax - 100); break;
        case "rdamp":  root.rpmDamp      = clamp(root.rpmDamp    + dir,        1,    10);    break;
        case "bcol":   root.barColors   = ((root.barColors + dir) % 3 + 3) % 3; break;
        // zone starts stay ordered: green <= yellow <= red <= RPM LIMIT
        case "gfrom":  root.greenFrom    = clamp(root.greenFrom  + dir * 100, 0, Math.min(root.yellowFrom, root.rpmmax)); break;
        case "yfrom":  root.yellowFrom   = clamp(step100(root.yellowFrom, dir), root.greenFrom, Math.min(root.redFrom, root.rpmmax)); break;
        case "rfrom":  root.redFrom      = clamp(step100(root.redFrom, dir), root.yellowFrom, root.rpmmax); break;
        case "red":    root.red          = clamp(root.red        + dir * 5,    0,    255);   break;
        case "green":  root.green        = clamp(root.green      + dir * 5,    0,    255);   break;
        case "blue":   root.blue         = clamp(root.blue       + dir * 5,    0,    255);   break;
        case "speed":  root.speedunits   = (root.speedunits === 0) ? 1 : 0;   break;
        case "dist":   root.distunits    = ((root.distunits + dir) % 3 + 3) % 3; break;
        case "chi":    root.coolantHigh  = clamp(root.coolantHigh + dir * (root.tempunits === 1 ? 5/9 : 1), 60, 150);  break;
        case "clo":    root.coolantLow   = clamp(root.coolantLow  + dir * (root.tempunits === 1 ? 5/9 : 1), 0,  140);  break;
        case "cun":    root.tempunits    = ((root.tempunits + dir) % 3 + 3) % 3;    break;
        case "fhi":    root.fuelHigh     = clamp(root.fuelHigh + dir, 0, 100); break;
        case "flo":    root.fuelLow      = clamp(root.fuelLow  + dir, 0, 100); break;
        case "fdmp":   root.fuelDamp     = clamp(root.fuelDamp + dir, 0, 20);   break;
        case "othi":   root.oilTempHigh  = clamp(root.oilTempHigh + dir * (root.oilTempUnits === 1 ? 5/9 : 1), 0, 250); break;
        case "otlo":   root.oilTempLow   = clamp(root.oilTempLow  + dir * (root.oilTempUnits === 1 ? 5/9 : 1), 0, 250); break;
        case "otun":   root.oilTempUnits = ((root.oilTempUnits + dir) % 3 + 3) % 3; break;
        case "pkon":   root.showPeakGauge = !root.showPeakGauge; break;
        case "pkpos":  root.peakGaugePosition = nextSlot(root.peakGaugePosition, dir, root.showTires ? root.tirePosition : 0); break;
        case "tron":   root.tireShow = ((root.tireShow + dir) % 3 + 3) % 3; break;
        case "trpos":  root.tirePosition = nextSlot(root.tirePosition, dir, root.showPeak ? root.peakGaugePosition : 0, 5); break;
        case "trpu":   root.tirePressUnits = ((root.tirePressUnits + dir) % 3 + 3) % 3; break;
        case "trtu":   root.tireTempUnits  = 1 - root.tireTempUnits;  break;
        case "trcold": root.tireTempCold = clamp(root.tireTempCold + dir, 0, Math.min(80, root.tireTempHot - 5)); break;
        case "trhot":  root.tireTempHot  = clamp(root.tireTempHot  + dir, root.tireTempCold + 5, 150); break;
        case "pkrpm":  root.peakShowRpm      = !root.peakShowRpm;      break;
        case "pkspd":  root.peakShowSpeed    = !root.peakShowSpeed;    break;
        case "pkafr":  root.peakShowAfr      = !root.peakShowAfr;      break;
        case "pkotm":  root.peakShowOilTemp  = !root.peakShowOilTemp;  break;
        case "pkopr":  root.peakShowOilPress = !root.peakShowOilPress; break;
        case "pkcol":  root.peakShowCoolant  = !root.peakShowCoolant;  break;
        case "pkrst":  if (dir > 0) root.resetPeaks(); break;
        case "ophi":   root.oilPressHigh = clamp(root.oilPressHigh + dir * (root.oilPressUnits === 1 ? 1.45038 : 1), 0, 200); break;
        case "oplo":   root.oilPressLow  = clamp(root.oilPressLow  + dir * (root.oilPressUnits === 1 ? 1.45038 : 1), 0, 200); break;
        case "opun":   root.oilPressUnits= ((root.oilPressUnits + dir) % 3 + 3) % 3; break;
        case "bhi":    root.batteryHigh  = clamp(root.batteryHigh + dir * 0.1, 0, 20); break;
        case "blo":    root.batteryLow   = clamp(root.batteryLow  + dir * 0.1, 0, 20); break;
        case "ahi":    root.afrHigh      = clamp(root.afrHigh + dir * (root.afrSource === 0 ? 0.1/14.7 : 0.01), 0.5, 1.5); break;
        case "alo":    root.afrLow       = clamp(root.afrLow  + dir * (root.afrSource === 0 ? 0.1/14.7 : 0.01), 0.5, 1.5); break;
        case "asrc":   root.afrSource    = ((root.afrSource + dir) % 3 + 3) % 3; break;
        case "night":  root.nightlight   = clamp(root.nightlight + dir * 5, 0, 100); break;
        case "swap":   root.placementSwap = !root.placementSwap; break;
        case "htn":    root.hideTachNums  = !root.hideTachNums;  break;
        case "hsl":    root.hideShiftLights = !root.hideShiftLights; break;
        case "mbtn":   root.showModeButtons = !root.showModeButtons; break;
        case "vshift": root.vShift = clamp(root.vShift + dir * 2, -40, 40); break;
        }
        root.settingsRev += 1;          // tells the menu to re-read the value text
    }

    // value shown on the right of each row
    function valueText(k) {
        if (isFx(k)) return root[k] ? "ON" : "OFF";
        if (isSg(k)) { var gv = root["shiftG" + k.charAt(2)]; return gv > 0 ? String(gv) : "MAIN"; }
        switch (k) {
        case "lrpm":   return String(root.launchRpm);
        case "mgrid":  return root.menuGrid ? "ON" : "OFF";
        case "lfile":  return root.wingLogoName === "" ? "DEFAULT"
                            : (root.wingLogoName.length > 14 ? root.wingLogoName.substring(0, 13) + "\u2026" : root.wingLogoName);
        case "ltint":  return root.logoTint === 1 ? "WHITE" : root.logoTint === 2 ? "ACCENT" : "OFF";
        case "rwing":  return root.tireShelfSel ? (root.showTires ? "TIRES" : "TIRES (AUTO)")
                            : ((root.rightWing === 0 && root.speedunits === 0) ? "0-100 TIMER" : root.rightWingNames[root.rightWing]);
        case "shift":  return String(root.rpmredline);
        case "rdamp":  return String(root.rpmDamp);
        case "bcol":   return root.barColors === 1 ? "ZONES" : root.barColors === 2 ? "BLEND" : "WHITE";
        case "gfrom":  return String(root.greenFrom);
        case "yfrom":  return String(root.yellowFrom);
        case "rfrom":  return String(root.redFrom);
        case "red":    return String(root.red);
        case "green":  return String(root.green);
        case "blue":   return String(root.blue);
        case "speed":  return root.speedunits === 0 ? "KM/H" : "MPH";
        case "dist":   return root.distunits === 2 ? "AUTO" : (root.distunits === 0 ? "KM" : "MI");
        case "chi":    return (root.tempunits === 1 ? Math.round(root.coolantHigh * 9/5 + 32) : Math.round(root.coolantHigh)) + "\u00B0";
        case "clo":    return (root.tempunits === 1 ? Math.round(root.coolantLow  * 9/5 + 32) : Math.round(root.coolantLow))  + "\u00B0";
        case "cun":    return root.tempunits === 0 ? "\u00B0C" : root.tempunits === 1 ? "\u00B0F" : "OFF";
        case "fhi":    return root.fuelHigh + "%";
        case "flo":    return root.fuelLow  + "%";
        case "fdmp":   return String(root.fuelDamp);
        case "othi":   return (root.oilTempUnits === 1 ? Math.round(root.oilTempHigh * 9/5 + 32) : Math.round(root.oilTempHigh)) + "\u00B0";
        case "otlo":   return (root.oilTempUnits === 1 ? Math.round(root.oilTempLow  * 9/5 + 32) : Math.round(root.oilTempLow))  + "\u00B0";
        case "otun":   return root.oilTempUnits === 0 ? "\u00B0C" : root.oilTempUnits === 1 ? "\u00B0F" : "OFF";
        case "tron":   return root.tireShow === 0 ? "OFF" : (root.tireShow === 1 ? "ON" : "AUTO");
        case "trpos":  return root.tirePosition === 1 ? "1 TL" : root.tirePosition === 2 ? "2 TR" : root.tirePosition === 3 ? "3 BL" : root.tirePosition === 4 ? "4 BR" : "SHELF";
        case "trpu":   return root.tirePressUnits === 2 ? "AUTO" : (root.tirePressUnits === 1 ? "BAR" : "PSI");
        case "trtu":   return root.tireTempUnits === 1 ? "\u00B0F" : "\u00B0C";
        case "trcold": return root.fmtTireTemp(root.tireTempCold);
        case "trhot":  return root.fmtTireTemp(root.tireTempHot);
        case "pkon":   return root.showPeakGauge ? "TRUE" : "FALSE";
        case "pkpos":  return root.peakGaugePosition === 1 ? "1 TL" : root.peakGaugePosition === 2 ? "2 TR" : root.peakGaugePosition === 3 ? "3 BL" : "4 BR";
        case "pkrpm":  return root.peakShowRpm      ? "TRUE" : "FALSE";
        case "pkspd":  return root.peakShowSpeed    ? "TRUE" : "FALSE";
        case "pkafr":  return root.peakShowAfr      ? "TRUE" : "FALSE";
        case "pkotm":  return root.peakShowOilTemp  ? "TRUE" : "FALSE";
        case "pkopr":  return root.peakShowOilPress ? "TRUE" : "FALSE";
        case "pkcol":  return root.peakShowCoolant  ? "TRUE" : "FALSE";
        case "pkrst":  return "PUSH \u25B2";
        case "ophi":   return root.oilPressUnits === 1 ? (root.oilPressHigh / 14.5038).toFixed(1) : String(Math.round(root.oilPressHigh));
        case "oplo":   return root.oilPressUnits === 1 ? (root.oilPressLow  / 14.5038).toFixed(1) : String(Math.round(root.oilPressLow));
        case "opun":   return root.oilPressUnits === 0 ? "PSI" : root.oilPressUnits === 1 ? "BAR" : "OFF";
        case "bhi":    return root.batteryHigh.toFixed(1) + "V";
        case "blo":    return root.batteryLow.toFixed(1) + "V";
        case "ahi":    return root.afrSource === 0 ? (root.afrHigh * 14.7).toFixed(1) : root.afrHigh.toFixed(2) + "\u03BB";
        case "alo":    return root.afrSource === 0 ? (root.afrLow  * 14.7).toFixed(1) : root.afrLow.toFixed(2)  + "\u03BB";
        case "asrc":   return root.afrSource === 0 ? "AFR" : root.afrSource === 1 ? "LAMBDA" : "OFF";
        case "night":  return root.nightlight === 0 ? "OFF" : String(root.nightlight);
        case "swap":   return root.placementSwap ? "TRUE" : "FALSE";
        case "htn":    return root.hideTachNums  ? "TRUE" : "FALSE";
        case "hsl":    return root.hideShiftLights ? "TRUE" : "FALSE";
        case "mbtn":   return root.showModeButtons ? "TRUE" : "FALSE";
        case "vshift": return (root.vShift > 0 ? "+" : "") + root.vShift + " px";
        case "exit":   return "SAVE";
        }
        return "";
    }

    function openMenu()  { menuOpen = true;  try { if (root.d) root.d.settings_on_offdata = 1; } catch (e) {} }
    function closeMenu() { menuOpen = false; try { if (root.d) root.d.settings_on_offdata = 0; } catch (e) {} }

    // ---- input handling (edge detection; polled as well as signal-driven) ---
    //  Menu closed: Up opens it. Menu open: Left / Right move, Up / Down act
    //  (open a group, change a value; numeric values repeat while held).
    function evalEdges() {
        var u = dUp(), dn = dDown(), l = dLeft(), r = dRight();
        if (!menuOpen) {
            if (u && !pUp) openMenu();
        } else {
            if (l && !pLeft)  menu.move(-1);
            if (r && !pRight) menu.move(1);
            if (u && !pUp)    menu.press(1);
            if (dn && !pDown) menu.press(-1);
            if ((!u && pUp) || (!dn && pDown)) menu.release();
        }
        pUp = u; pDown = dn; pLeft = l; pRight = r;
        // mirror the flasher/bulb state (poll-driven; works without change signals)
        root.tLeftActive  = ((root.inputs & 0x40) !== 0);
        root.tRightActive = ((root.inputs & 0x80) !== 0);
    }
    Connections {
        target: root.d
        ignoreUnknownSignals: true
        function onInputsdataChanged()     { root.evalEdges(); }
        function onUdp_packetdataChanged() { root.evalEdges(); }
    }
    // Some backends update inputsdata without emitting a change signal, so the
    // Connections above may never fire on the hardware. Poll as a fallback —
    // evalEdges() is edge-triggered (via pUp/pDown/...), so this is harmless.
    Timer {
        interval: 30; running: true; repeat: true
        onTriggered: root.evalEdges()
    }

    // ---- settings focus (as in AgeSolo): a pulsing outline around the part of the
    //      dash the selected menu row edits. [x, y, w, h] in dash coordinates, or
    //      null for rows that affect the whole screen (colors, V-shift, edge flash ...).
    readonly property var focusRect: {
        var k = menuOpen ? menu.focusKey : "";
        if (k === "") return null;
        var bar = [0, 0, 800, 300], oilP = [178, 190, 142, 58], oilT = [178, 244, 142, 58];
        var afrB = [480, 190, 142, 58], cool = [480, 244, 142, 58], rw = [640, 304, 140, 66];
        switch (k) {
        case "shift": case "rdamp": case "bcol": case "gfrom": case "yfrom": case "rfrom": return bar;
        case "htn": case "fxBloom": case "fxLimiter": case "fxCold": case "fxLaunch": case "lrpm": return bar;
        case "hsl": case "fxSeq":                 return [8, 0, 784, 28];
        case "sg1": case "sg2": case "sg3": case "sg4": case "sg5": case "sg6": return bar;
        case "fxRoll":                            return [322, 118, 156, 144];
        // the speed readout: big under the gear, or left of the arc when RPM/SPEED SWAP is on
        case "speed":                             return placementSwap ? [20, 304, 140, 66] : [300, 304, 200, 100];
        case "swap":                              return [20, 304, 480, 100];        // both readouts it swaps
        case "dist":                              return [150, 302, 500, 32];
        case "rwing": case "lfile": case "ltint": case "fxBest": return rw;
        case "mbtn":                              return [630, 409, 162, 42];
        case "chi": case "clo": case "cun":       return cool;
        case "fhi": case "flo": case "fdmp":      return [582, 370, 208, 36];
        case "othi": case "otlo": case "otun":    return oilT;
        case "ophi": case "oplo": case "opun":    return oilP;
        case "bhi": case "blo":                   return [10, 370, 196, 36];
        case "ahi": case "alo": case "asrc":      return afrB;
        case "pkon": case "pkpos": case "pkrpm": case "pkspd": case "pkafr": case "pkotm": case "pkopr": case "pkcol": case "pkrst":
                                                  return [peakX - 4, peakY - 4, 142, 58];
        case "tron": case "trpos": case "trpu": case "trtu": case "trcold": case "trhot":
                                                  return tirePosition === 5 ? [tireX - 6, tireY - 4, 136, 74] : [tireX - 4, tireY - 4, 142, 58];
        case "fxAccel":                           return [332, 386, 136, 20];
        case "fxStreaks":                         return [300, 236, 200, 34];
        case "fxBanner":                          return [2, 294, 796, 70];
        }
        return null;
    }
    property real focusPulse: 1
    SequentialAnimation {
        running: root.focusRect !== null
        loops: Animation.Infinite
        onRunningChanged: if (!running) root.focusPulse = 1
        NumberAnimation { target: root; property: "focusPulse"; to: 0.25; duration: 500; easing.type: Easing.InOutSine }
        NumberAnimation { target: root; property: "focusPulse"; to: 1;    duration: 500; easing.type: Easing.InOutSine }
    }

    // ---- FX demo -------------------------------------------------------------
    //  The effects are event-driven, so parked in the settings menu most of them
    //  would never play. While an FX row that is ON is selected, the live frame is
    //  fed SIMULATED inputs that trigger that one effect on a loop ("DEMO" shows
    //  above the frame). The simulated values replace rpm / speed / gear (and oil
    //  temp / pressure, RACE input) only while this is active; session peaks, the
    //  0-60 timer, peak g and the session timer ignore them.
    readonly property string demoKey: {
        var rev = settingsRev;                               // re-check after a toggle
        if (!menuOpen) return "";
        var k = menu.focusKey;
        if (k === "lrpm") return fxLaunch ? "fxLaunch" : "";
        if (isSg(k)) return k;
        return (k !== "" && isFx(k) && root[k]) ? k : "";
    }
    readonly property bool demoOn: demoKey !== ""
    // entering / leaving a demo jumps the speed: drop the accel history so the jump
    // is never read as a real acceleration (keeps PEAK G clean)
    onDemoOnChanged: { spdBuf = []; accelG = 0; }
    property real demoT: 0             // seconds since this demo started (wall clock, so it never runs slow)
    property real demoPrev: 0
    property real demoStart: 0
    property real demoRpm: 0
    property real demoSpeed: 0
    property int  demoGear: 3
    property real demoOilT: 90
    property bool demoRace: false
    onDemoKeyChanged: { demoT = 0; demoPrev = -1; demoStart = Date.now(); demoRace = false; if (demoOn) demoStep(); }
    function demoTri(t, period) { var p = (t % period) / period; return p < 0.5 ? p * 2 : 2 - p * 2; }   // 0..1..0
    function demoStep() {
        var t = demoT, k = demoKey, c, r = 3000, sp = 100, g = 3;
        if (isSg(k)) {                                       // that gear, revs climbing to its shift point
            g = parseInt(k.charAt(2)); c = t % 4.0;
            var sgv = shiftFor(g);
            r = c < 2.2 ? sgv * (0.55 + 0.45 * c / 2.2) : (c < 3.4 ? sgv + 250 : sgv * 0.55); sp = 40 + g * 25;
        } else if (k === "fxSeq" || k === "fxEdge" || k === "fxBloom") {
            c = t % 4.0;                                     // climb to the shift point, hold past it, drop
            r = c < 2.2 ? shiftNow * (0.55 + 0.45 * c / 2.2) : (c < 3.4 ? shiftNow + 250 : shiftNow * 0.55);
            if (k === "fxBloom") r = c < 2.2 ? revRedStart - 1500 + 1900 * c / 2.2 : (c < 3.4 ? revRedStart + 400 : revRedStart - 1500);
            sp = 130;
        } else if (k === "fxLimiter") {
            c = t % 4.0; r = c < 1.8 ? rpmmax * (0.6 + 0.4 * c / 1.8) : (c < 3.3 ? rpmmax : rpmmax * 0.6); sp = 150;
        } else if (k === "fxRoll") {
            g = [1, 2, 3, 4, 3, 2][Math.floor(t / 0.9) % 6]; r = 4200; sp = 30 + g * 22;
        } else if (k === "fxLaunch") {
            c = t % 5.0;                                     // rev up into the band, hold, go
            r = c < 1.6 ? 2100 + (launchRpm - 2100) * c / 1.6 : launchRpm;
            sp = c < 3.6 ? 0 : 25; g = 1;
        } else if (k === "fxAccel") {
            sp = 60 + 90 * demoTri(t, 5.0); r = 3000 + 2500 * demoTri(t, 5.0);
        } else if (k === "fxStreaks") {
            sp = 240 * demoTri(t, 6.0); r = 2500 + 3500 * demoTri(t, 6.0); g = 4;
        } else if (k === "fxBest") {
            r = 4500; sp = 120;
            if (Math.floor(t / 2.2) !== Math.floor(demoPrev / 2.2)) bestAnim.restart();
        } else if (k === "fxRace") {
            r = 4500; sp = 120; demoRace = (t % 3.2) > 1.0;
        } else if (k === "fxBanner") {
            r = 3500; sp = 90;
            if (Math.floor(t / 4.4) !== Math.floor(demoPrev / 4.4)) {
                bannerText = (Math.floor(t / 4.4) % 2) ? "COOLANT OVERTEMP" : "LOW OIL PRESSURE"; bannerAnim.restart();
            }
        } else if (k === "fxCold") {
            r = 2500; sp = 60; demoOilT = oilTempLow - 55 + 60 * ((t % 6.0) / 6.0);    // oil warming -> ceiling rises
        } else if (k === "fxShutdown") {
            c = t % 5.0; r = c < 1.5 ? 3000 : 0; sp = 0; g = 0;      // run, then stop -> sweep out and back
        }
        demoRpm = Math.max(0, Math.min(rpmmax, r)); demoSpeed = sp; demoGear = g;
    }
    Timer { interval: 50; repeat: true; running: root.demoOn; onTriggered: { root.demoPrev = root.demoT; root.demoT = (Date.now() - root.demoStart) / 1000; root.demoStep(); } }

    // ---- settings screen -----------------------------------------------------
    //  The two-level menu (SettingsMenu.qml, from the AgeSolo dash) slides in on
    //  the left while the LIVE dash shrinks into the frame on the right (see
    //  dashView.menuAmt), so every change is seen on the real thing. The help
    //  line for the selected row sits under the frame.
    SettingsMenu {
        id: menu
        z: 5
        target: root
        open: root.menuOpen
        schema: root.menuGroups
        labelFont: root.menuFont
        valueFont: root.menuFont
        cText:   root.fg
        cBox:    root.gray(18)
        cPanel:  root.gray(4)
        cPinned: root.gray(44)
        cAccent: root.accent
        onExitRequested: { root.saveConfig(); root.closeMenu(); }
    }
    Item {
        z: 4
        opacity: dashView.menuAmt
        visible: opacity > 0.01
        Text {
            x: 446; y: 66; text: root.demoOn ? "DEMO" : "LIVE"; color: root.demoOn ? root.accent : root.fgDim
            font.pixelSize: 12; font.bold: true; font.letterSpacing: 2; font.family: root.menuFont
        }
        Rectangle {      // frame around the shrunken dash
            x: 444; y: 84; width: 352; height: 213
            color: "transparent"; border.width: 2; border.color: root.accent
        }
        Rectangle {      // backing so the help stays readable over the moving grid
            visible: root.menuGrid
            x: 440; y: 303; width: 356; height: helpLine.height + 14
            color: root.gray(4); opacity: 0.90
            border.width: 1; border.color: root.gray(18)
        }
        Text {           // help for the selected row (or how to navigate)
            id: helpLine
            x: 446; y: 310; width: 346; wrapMode: Text.WordWrap
            text: menu.focusKey !== "" ? root.helpText(menu.focusKey)
                : (menu.level === 0 ? "Pick a group with Left / Right, then Up or Down to open it. Save & Exit stores the settings."
                                    : "Up or Down returns to the groups.")
            color: root.fg2; font.pixelSize: 15; font.family: root.menuFont
        }
    }

    // ---- rev-lag debug readout (OFF by default). Flip showRawRpm to true to
    //      compare the raw rpm (from rpmtest) against the smoothed value on the
    //      needle while tuning a dash: if "raw" tracks the rev but "disp" trails,
    //      the lag is the spring (tune RPM DAMPING); if "raw" itself trails, the
    //      lag is upstream in the rpmdata feed. Sits below the cowl line (y:54).
    Rectangle {
        visible: root.showRawRpm
        x: 4; y: 54; width: dbgText.implicitWidth + 8; height: dbgText.implicitHeight + 4
        color: "#000000"; opacity: 0.55; radius: 4
    }
    Text {
        id: dbgText
        visible: root.showRawRpm
        x: 8; y: 56
        color: "#ffd23a"
        font.pixelSize: 14; font.bold: true
        font.family: uiFontR.status === FontLoader.Ready ? uiFontR.name : "sans-serif"
        text: "raw " + Math.round(root.rpm)
              + "   disp " + Math.round(root.rpmDisplay)
              + "   \u0394 " + Math.round(root.rpm - root.rpmDisplay)
    }

    // ---- raw-sensor readout (OFF by default). Flip showRawSensors to true to
    //      see the RAW values the host sends, to check unit/scale assumptions
    //      (e.g. is oilpressuredata really PSI?). Stacks under the rev-lag line.
    Rectangle {
        visible: root.showRawSensors
        x: 4; y: 76; width: rawSensText.implicitWidth + 8; height: rawSensText.implicitHeight + 4
        color: "#000000"; opacity: 0.55; radius: 4
    }
    Text {
        id: rawSensText
        visible: root.showRawSensors
        x: 8; y: 78
        color: "#7ee787"
        font.pixelSize: 13; font.bold: true
        font.family: uiFontR.status === FontLoader.Ready ? uiFontR.name : "sans-serif"
        text: "oilP=" + (root.d ? root.d.oilpressuredata : "?")
              + "  oilT=" + (root.d ? root.d.oiltempdata : "?")
              + "  cool=" + (root.d ? root.d.watertempdata : "?")
              + "  o2=" + (root.d ? root.d.o2data : "?")
              + "  spd=" + (root.d ? root.d.speeddata : "?")
              + "\ntpms " + (root.tpmsAvail ? ("src=" + root.tp.source + " stat=" + root.tp.statuses + " alarm=" + root.tp.alarms
                                             + " lowBatt=" + root.tp.lowBatteries + " warn=" + root.tp.warning) : "none")
    }
}
