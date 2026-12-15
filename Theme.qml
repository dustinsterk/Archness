import QtQuick 2.3

QtObject {
    // palette
    property color white:    "#ffffff"   // text + box borders
    property color black:    "#000000"
    property color boxFill:  "#474747"
    property color panel:    "#0a1712"   // opaque backing of the option column
    property color yellow:   "#ffd400"   // header mark + rules
    property color textDim:  "#9a9a9a"   // "pinned" group fill
    property color boxEdge:  "#CFCFCF"   // arrow square

    // boxes
    readonly property int borderW: 2
    readonly property int boxH:    28              // 12 groups x 28 + 11 gaps x 2 = 358 px: fits the 370 px between header and footer
    readonly property int gap:     2

    // layout
    readonly property int pad:   14
    readonly property int headH: 64
    readonly property int footH: 36
    readonly property int catW:  160              // group column
    readonly property int flyW:  236              // option column

    // motion
    readonly property int pulseMs: 700            // one white->black fade
    readonly property int slideMs: 220
    readonly property int stagger: 50
}
