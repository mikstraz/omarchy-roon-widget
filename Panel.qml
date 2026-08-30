import QtQuick
import Quickshell
import Quickshell.Io
import qs.Ui
import qs.Commons

// Roon bar widget: now-playing icon in the bar; panel with transport
// controls, seek, zone selection, and library browsing. Talks to the
// localhost bridge daemon (daemon/roon-daemon.js) over HTTP.
//
// Bar button: left click opens the panel, right click play/pause,
// middle click next track.
Panel {
  id: root
  moduleName: "xpresso.roon"
  ipcTarget: "xpresso.roon"

  readonly property string apiBase: "http://127.0.0.1:9377"

  // ---- Daemon state, refreshed by the status poll.
  property bool daemonUp: false
  property bool paired: false
  property string coreName: ""
  // Why the bridge is not connected, phrased by the daemon (which is the only
  // side that knows the errno). Empty whenever paired.
  property string problemTitle: ""
  property string problemDetail: ""
  property var zones: []
  property string selectedZoneId: ""

  readonly property var zone: {
    for (var i = 0; i < zones.length; i++)
      if (zones[i].zone_id === selectedZoneId) return zones[i]
    return zones.length > 0 ? zones[0] : null
  }

  readonly property var nowPlaying: zone ? zone.now_playing : null
  readonly property bool playing: zone ? zone.state === "playing" : false
  readonly property string npTitle: nowPlaying ? nowPlaying.line1 : ""
  readonly property string npArtist: nowPlaying ? nowPlaying.line2 : ""
  readonly property string npAlbum: nowPlaying ? nowPlaying.line3 : ""

  // ---- Browse state.
  property var browseList: null
  property var browseItems: []
  property bool browseLoading: false
  property string browseMessage: ""
  property var inputItem: null

  // ---- Volume control state.
  // While the user drags / just released, hold their chosen value so the
  // slider does not snap back to the API value before the Roon Core has
  // processed the command.  volumeTargetActive gates the binding; a numeric
  // sentinel cannot be used because Roon dB volumes are negative.
  property real volumeTarget: 0
  property bool volumeTargetActive: false

  Timer {
    id: volumeTargetClear
    interval: 1500
    onTriggered: root.volumeTargetActive = false
  }

  // Preferred default zone, set via: omarchy bar set xpresso.roon defaultZone <name>
  readonly property string defaultZoneName: String(setting("defaultZone", "")).toLowerCase()

  // Last zone the user picked, persisted across shell restarts.
  property string savedZone: ""
  property FileView zoneStateFile: FileView {
    path: Quickshell.env("HOME") + "/.local/state/omarchy/roon-zone"
    printErrors: false
    onLoaded: root.savedZone = String(text() || "").trim().toLowerCase()
  }

  function persistZone(displayName) {
    savedZone = String(displayName).toLowerCase()
    zoneSaveProc.command = ["bash", "-c",
      'mkdir -p "$HOME/.local/state/omarchy" && printf %s "$1" > "$HOME/.local/state/omarchy/roon-zone"',
      "--", displayName]
    zoneSaveProc.running = true
  }

  Process { id: zoneSaveProc }

  function zoneIdByName(name) {
    if (name === "") return ""
    for (var i = 0; i < zones.length; i++) {
      var zn = String(zones[i].display_name).toLowerCase()
      if (zn === name || zn.indexOf(name) >= 0) return zones[i].zone_id
    }
    return ""
  }

  onZonesChanged: {
    if (zones.length === 0) return
    for (var i = 0; i < zones.length; i++)
      if (zones[i].zone_id === selectedZoneId) return
    // Prefer the last zone the user picked, then the configured default,
    // then a playing zone, then the first zone.
    var picked = zoneIdByName(savedZone) || zoneIdByName(defaultZoneName)
    if (picked !== "") { selectedZoneId = picked; return }
    for (var j = 0; j < zones.length; j++)
      if (zones[j].state === "playing") { selectedZoneId = zones[j].zone_id; return }
    selectedZoneId = zones[0].zone_id
  }

  onOpenedChanged: {
    if (!opened) return
    refreshStatus()
    if (!browseList) doBrowse({ pop_all: 1 })
  }

  function refreshStatus() {
    if (!statusProc.running) statusProc.running = true
  }

  function fmtTime(s) {
    s = Math.max(0, Math.floor(s || 0))
    var m = Math.floor(s / 60)
    var sec = s % 60
    return m + ":" + (sec < 10 ? "0" : "") + sec
  }

  function control(action) {
    if (!zone) return
    controlProc.command = ["curl", "-fsS", "--max-time", "3",
      apiBase + "/control?zone=" + encodeURIComponent(zone.zone_id) + "&action=" + action]
    controlProc.running = true
  }

  function seekTo(pos) {
    if (!zone) return
    seekProc.command = ["curl", "-fsS", "--max-time", "3",
      apiBase + "/seek?zone=" + encodeURIComponent(zone.zone_id) + "&pos=" + Math.round(pos)]
    seekProc.running = true
  }

  // Volume control and mute logic
  function setVolume(v) {
    if (!zone || !zone.volume) return
    volumeProc.command = ["curl", "-fsS", "--max-time", "3",
      apiBase + "/volume?zone=" + encodeURIComponent(zone.zone_id) + "&how=absolute&value=" + v]
    volumeProc.running = true
  }

  function toggleMute() {
    if (!zone || !zone.volume) return
    var how = zone.volume.is_muted ? "unmute" : "mute"
    volumeProc.command = ["curl", "-fsS", "--max-time", "3",
      apiBase + "/volume?zone=" + encodeURIComponent(zone.zone_id) + "&how=" + how]
    volumeProc.running = true
  }

  // params: { item_key, input, pop_all, pop_levels } — all optional.
  function doBrowse(params) {
    var url = apiBase + "/browse?zone=" + encodeURIComponent(zone ? zone.zone_id : "")
    if (params.item_key) url += "&item_key=" + encodeURIComponent(params.item_key)
    if (params.input !== undefined) url += "&input=" + encodeURIComponent(params.input)
    if (params.pop_all) url += "&pop_all=1"
    if (params.pop_levels) url += "&pop_levels=" + params.pop_levels
    browseLoading = true
    browseMessage = ""
    browseProc.command = ["curl", "-fsS", "--max-time", "8", url]
    browseProc.running = true
  }

  function itemClicked(item) {
    if (!item.item_key) return
    if (item.input_prompt) {
      inputItem = item
      Qt.callLater(function() {
        searchField.text = ""
        searchField.forceActiveFocus()
      })
      return
    }
    doBrowse({ item_key: item.item_key })
  }

  function submitInput() {
    if (!inputItem) return
    var item = inputItem
    inputItem = null
    doBrowse({ item_key: item.item_key, input: searchField.text })
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function cancelInput() {
    inputItem = null
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  // ---- HTTP plumbing (curl, matching the shell's fetch idiom).

  Process {
    id: statusProc
    command: ["curl", "-fsS", "--max-time", "2", root.apiBase + "/status"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var raw = String(text || "").trim()
        if (!raw) { root.daemonUp = false; return }
        try {
          var r = JSON.parse(raw)
          root.daemonUp = true
          root.paired = !!r.paired
          root.coreName = r.core_name || ""
          root.problemTitle = r.problem_title || ""
          root.problemDetail = r.problem_detail || ""
          root.zones = r.zones || []
        } catch (e) {
          root.daemonUp = false
        }
      }
    }
    onExited: function(code) { if (code !== 0) root.daemonUp = false }
  }

  Process {
    id: controlProc
    onExited: statusRefreshDelay.restart()
  }

  Process {
    id: seekProc
    onExited: statusRefreshDelay.restart()
  }

  // Add extra process for the volume control
  Process {
    id: volumeProc
    onExited: statusRefreshDelay.restart()
  }

  // Give the core a beat to apply the command before re-reading state.
  Timer {
    id: statusRefreshDelay
    interval: 350
    onTriggered: root.refreshStatus()
  }

  Process {
    id: browseProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.browseLoading = false
        var raw = String(text || "").trim()
        if (!raw) return
        try {
          var r = JSON.parse(raw)
          if (r.action === "list") {
            root.browseList = r.list
            root.browseItems = r.items || []
            browseView.contentY = 0
          } else if (r.action === "message") {
            root.browseMessage = r.message || ""
          } else {
            // "none": an action fired (e.g. Play Album). Reload the current
            // list and pick up the new playback state.
            root.doBrowse({})
            statusRefreshDelay.restart()
          }
        } catch (e) {
          root.browseMessage = "Roon browse failed"
        }
      }
    }
    onExited: function(code) { if (code !== 0) root.browseLoading = false }
  }

  Timer {
    interval: root.opened ? 2000 : 5000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refreshStatus()
  }

  // ---- Bar button.

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󰝚"
    foreground: root.playing ? root.bar.barForeground : Qt.darker(root.bar.barForeground, 1.5)
    tooltipText: root.npTitle !== ""
      ? root.npTitle + (root.npArtist ? " — " + root.npArtist : "")
      : "Roon"

    onPressed: function(b) {
      if (b === Qt.RightButton) root.control("playpause")
      else if (b === Qt.MiddleButton) root.control("next")
      else root.toggle()
    }
  }

  // ---- Panel.

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(380))
    contentHeight: panel.fittedContentHeight(panelColumn.implicitHeight, Style.space(640))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: root.inputItem !== null
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Column {
        id: panelColumn
        width: parent.width
        spacing: Style.space(12)

        // ---- Daemon/pairing states.
        Column {
          visible: !root.daemonUp || !root.paired
          width: parent.width
          spacing: Style.space(6)

          Text {
            text: !root.daemonUp
              ? "Roon bridge is not running"
              : (root.problemTitle || "Waiting for Roon Core…")
            color: root.bar.foreground
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.subtitle
            font.bold: true
          }
          Text {
            width: parent.width
            wrapMode: Text.WordWrap
            text: !root.daemonUp
              ? "Start it with: systemctl --user start omarchy-roon"
              : (root.problemDetail
                 || "If this is the first run, enable “Omarchy Bar” in Roon → Settings → Extensions on any Roon remote.")
            color: Qt.darker(root.bar.foreground, 1.4)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.bodySmall
          }
        }

        // ---- Zone selector.
        // Adjusted width of zone selector to make room for the volume control
        Row {
          visible: root.paired && root.zones.length > 0
          width: parent.width
          spacing: Style.space(10)

          Dropdown {
            id: zoneDropdown
            visible: root.paired && root.zones.length > 0
            width: parent.width - (root.zone && root.zone.volume ? parent.width / 2 + Style.space(10) : 0)
            showLabel: false
            fontFamily: root.bar.fontFamily
            value: root.zone ? root.zone.zone_id : ""
            options: {
              var list = []
              for (var i = 0; i < root.zones.length; i++)
                list.push({ value: root.zones[i].zone_id, label: root.zones[i].display_name })
              return list
            }
            onChanged: function(value) {
              root.selectedZoneId = value
              for (var i = 0; i < root.zones.length; i++)
                if (root.zones[i].zone_id === value) root.persistZone(root.zones[i].display_name)
              root.refreshStatus()
            }
          }

          // Volume: speaker icon + slider
          Row {
            visible: root.zone !== null && root.zone.volume !== null
            width: parent.width / 2
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(6)

            Text {
              anchors.verticalCenter: parent.verticalCenter
              text: root.zone && root.zone.volume && root.zone.volume.is_muted ? "󰝟" : "󰕾"
              color: Qt.darker(root.bar.foreground, 1.3)
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.body

              MouseArea {
                anchors.fill: parent
                anchors.margins: -Style.space(4)
                cursorShape: Qt.PointingHandCursor
                onClicked: root.toggleMute()
              }
            }

            PanelSlider {
              id: volumeSlider
              width: parent.width - Style.space(26)
              anchors.verticalCenter: parent.verticalCenter
              bar: root.bar
              minimum: root.zone && root.zone.volume ? root.zone.volume.min : 0
              maximum: root.zone && root.zone.volume ? root.zone.volume.max : 100
              step: root.zone && root.zone.volume ? root.zone.volume.step : 1

              // Show the user's chosen value until the Roon Core confirms it.
              // volumeTargetActive gates the hold; a numeric sentinel cannot
              // be used because Roon dB volumes are negative.
              value: root.volumeTargetActive ? root.volumeTarget : (root.zone && root.zone.volume ? root.zone.volume.value : 0)

              // onMoved fires continuously during drag — mirrors how the
              // Omarchy audio panel drives its own sliders.  We debounce so
              // we don't flood the Core with a curl per pixel.
              onMoved: function(v) {
                root.volumeTarget = v
                root.volumeTargetActive = true
                volumeSendTimer.restart()
                volumeTargetClear.restart()
              }

              // onReleased fires once at mouse-up with the final value.
              // Always send immediately so the command goes even if the user
              // clicked without dragging.
              onReleased: function(v) {
                root.volumeTarget = v
                root.volumeTargetActive = true
                root.setVolume(v)
                volumeSendTimer.stop()
                volumeTargetClear.restart()
              }
            }

            // Debounce timer: needed to stop the volume bar jumping around after selection
            Timer {
              id: volumeSendTimer
              interval: 120
              onTriggered: root.setVolume(root.volumeTarget)
            }
          }
        }

        // ---- Now playing hero.
        Row {
          visible: root.paired && root.nowPlaying !== null
          width: parent.width
          spacing: Style.space(12)

          BorderSurface {
            width: Style.space(72)
            height: Style.space(72)
            radius: Style.spacing.labelGap
            color: Style.normalFillFor(root.bar.foreground, Color.accent)
            borderSpec: Border.controlSpec("normal", root.bar.foreground, Color.accent)

            Image {
              anchors.fill: parent
              anchors.margins: Style.space(2)
              fillMode: Image.PreserveAspectCrop
              asynchronous: true
              source: root.nowPlaying && root.nowPlaying.image_key
                ? root.apiBase + "/image?key=" + root.nowPlaying.image_key + "&w=200&h=200"
                : ""
              visible: source !== ""
            }

            Text {
              anchors.centerIn: parent
              visible: !root.nowPlaying || !root.nowPlaying.image_key
              text: "󰝚"
              color: root.bar.foreground
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.displayLarge
            }
          }

          Column {
            width: parent.width - Style.space(84)
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(3)

            Text {
              width: parent.width
              text: root.npTitle || "Nothing playing"
              color: root.bar.foreground
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.subtitle
              font.bold: true
              elide: Text.ElideRight
            }
            Text {
              width: parent.width
              visible: text !== ""
              text: root.npArtist
              color: Qt.darker(root.bar.foreground, 1.3)
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.bodySmall
              elide: Text.ElideRight
            }
            Text {
              width: parent.width
              visible: text !== ""
              text: root.npAlbum
              color: Qt.darker(root.bar.foreground, 1.6)
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
            }
          }
        }

        // ---- Seek bar.
        Column {
          visible: root.paired && root.nowPlaying !== null && root.nowPlaying.length > 0
          width: parent.width
          spacing: Style.space(2)

          PanelSlider {
            id: seekSlider
            width: parent.width
            bar: root.bar
            minimum: 0
            maximum: root.nowPlaying ? Math.max(1, root.nowPlaying.length) : 1
            value: root.nowPlaying ? root.nowPlaying.seek_position : 0
            integer: true
            onReleased: function(v) { if (root.zone && root.zone.is_seek_allowed) root.seekTo(v) }
          }

          Item {
            width: parent.width
            height: timeLeft.implicitHeight

            Text {
              id: timeLeft
              anchors.left: parent.left
              text: root.fmtTime(seekSlider.dragging ? seekSlider.liveValue : (root.nowPlaying ? root.nowPlaying.seek_position : 0))
              color: Qt.darker(root.bar.foreground, 1.5)
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.caption
            }
            Text {
              anchors.right: parent.right
              text: root.fmtTime(root.nowPlaying ? root.nowPlaying.length : 0)
              color: Qt.darker(root.bar.foreground, 1.5)
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.caption
            }
          }
        }

        // ---- Transport controls.
        Row {
          visible: root.paired && root.zone !== null
          anchors.horizontalCenter: parent.horizontalCenter
          spacing: Style.space(6)

          Button {
            iconText: "󰒮"
            foreground: root.bar.foreground
            horizontalPadding: Style.spacing.controlPaddingX
            verticalPadding: Style.spacing.controlPaddingY
            enabled: root.zone && root.zone.is_previous_allowed
            opacity: enabled ? 1.0 : 0.4
            onClicked: root.control("previous")
          }

          Button {
            iconText: root.playing ? "󰏤" : "󰐊"
            foreground: root.bar.foreground
            horizontalPadding: Style.spacing.panelGap
            verticalPadding: Style.spacing.controlPaddingY
            iconSize: Style.font.iconLarge
            enabled: root.zone && (root.zone.is_pause_allowed || root.zone.is_play_allowed)
            opacity: enabled ? 1.0 : 0.4
            onClicked: root.control("playpause")
          }

          Button {
            iconText: "󰒭"
            foreground: root.bar.foreground
            horizontalPadding: Style.spacing.controlPaddingX
            verticalPadding: Style.spacing.controlPaddingY
            enabled: root.zone && root.zone.is_next_allowed
            opacity: enabled ? 1.0 : 0.4
            onClicked: root.control("next")
          }
        }

        PanelSeparator {
          visible: root.paired
          foreground: root.bar.foreground
        }

        // ---- Browse header: back / title / home.
        Item {
          visible: root.paired
          width: parent.width
          height: Math.max(browseTitle.implicitHeight, backButton.implicitHeight)

          Button {
            id: backButton
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            iconText: "󰁍"
            foreground: root.bar.foreground
            horizontalPadding: Style.spacing.controlPaddingX
            verticalPadding: Style.spacing.controlPaddingY
            enabled: root.browseList && root.browseList.level > 0
            opacity: enabled ? 1.0 : 0.3
            onClicked: root.doBrowse({ pop_levels: 1 })
          }

          Text {
            id: browseTitle
            anchors.centerIn: parent
            width: parent.width - Style.space(90)
            horizontalAlignment: Text.AlignHCenter
            text: root.browseLoading ? "Loading…" : (root.browseList ? root.browseList.title : "Library")
            color: Qt.darker(root.bar.foreground, 1.2)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.body
            font.letterSpacing: 1
            elide: Text.ElideMiddle
          }

          Button {
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            iconText: "󰋜"
            foreground: root.bar.foreground
            horizontalPadding: Style.spacing.controlPaddingX
            verticalPadding: Style.spacing.controlPaddingY
            onClicked: root.doBrowse({ pop_all: 1 })
          }
        }

        // ---- Inline input (Roon search prompts).
        Row {
          visible: root.paired && root.inputItem !== null
          width: parent.width
          spacing: Style.space(6)

          TextField {
            id: searchField
            width: parent.width - Style.space(28)
            placeholderText: root.inputItem ? (root.inputItem.input_prompt || "Search") : ""
            foreground: root.bar.foreground
            font.family: root.bar.fontFamily

            Keys.onPressed: function(event) {
              if (event.key === Qt.Key_Escape) {
                root.cancelInput()
                event.accepted = true
              } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                root.submitInput()
                event.accepted = true
              }
            }
          }

          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: "✕"
            color: Qt.darker(root.bar.foreground, 1.4)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.bodySmall

            MouseArea {
              anchors.fill: parent
              anchors.margins: -Style.space(4)
              cursorShape: Qt.PointingHandCursor
              onClicked: root.cancelInput()
            }
          }
        }

        Text {
          visible: root.paired && root.browseMessage !== ""
          width: parent.width
          wrapMode: Text.WordWrap
          text: root.browseMessage
          color: Qt.darker(root.bar.foreground, 1.4)
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.bodySmall
          font.italic: true
        }

        // ---- Browse list.
        ListView {
          id: browseView
          visible: root.paired && root.browseItems.length > 0
          width: parent.width
          height: Math.min(contentHeight, Style.space(340))
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          model: root.browseItems
          spacing: Style.space(2)

          delegate: Rectangle {
            required property var modelData

            readonly property bool clickable: modelData.item_key !== ""
            readonly property bool isAction: modelData.hint === "action" || modelData.hint === "action_list"
            readonly property bool hasArt: modelData.image_key !== ""

            width: browseView.width
            height: Math.max(itemColumn.implicitHeight, hasArt ? Style.space(40) : 0) + Style.space(12)
            radius: Style.cornerRadius
            color: itemArea.containsMouse && clickable ? Style.hoverFillFor(root.bar.foreground, Color.accent) : "transparent"

            Row {
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.leftMargin: Style.space(10)
              anchors.rightMargin: Style.space(10)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(8)

              BorderSurface {
                visible: hasArt
                width: Style.space(40)
                height: Style.space(40)
                anchors.verticalCenter: parent.verticalCenter
                radius: Style.spacing.labelGap
                color: Style.normalFillFor(root.bar.foreground, Color.accent)
                borderSpec: Border.controlSpec("normal", root.bar.foreground, Color.accent)

                Image {
                  anchors.fill: parent
                  anchors.margins: 1
                  fillMode: Image.PreserveAspectCrop
                  asynchronous: true
                  sourceSize.width: 80
                  sourceSize.height: 80
                  source: hasArt ? root.apiBase + "/image?key=" + modelData.image_key + "&w=80&h=80" : ""
                  onStatusChanged: if (status === Image.Error) console.log("xpresso.roon: art load failed:", source)
                }
              }

              Text {
                visible: isAction
                anchors.verticalCenter: parent.verticalCenter
                text: "󰐊"
                color: root.bar.foreground
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.bodySmall
              }

              Column {
                id: itemColumn
                anchors.verticalCenter: parent.verticalCenter
                width: parent.width - (hasArt ? Style.space(48) : 0) - (isAction ? Style.space(40) : Style.space(20))
                spacing: Style.space(1)

                Text {
                  width: parent.width
                  text: modelData.title
                  color: itemArea.containsMouse && clickable
                    ? Style.hoverStateColor(root.bar.foreground, Color.accent)
                    : root.bar.foreground
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.body
                  elide: Text.ElideRight
                }
                Text {
                  width: parent.width
                  visible: text !== ""
                  text: modelData.subtitle
                  color: Qt.darker(root.bar.foreground, 1.5)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }
              }

              Text {
                visible: !isAction && clickable
                anchors.verticalCenter: parent.verticalCenter
                text: "󰅂"
                color: Qt.darker(root.bar.foreground, 1.6)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.bodySmall
              }
            }

            MouseArea {
              id: itemArea
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: parent.clickable ? Qt.PointingHandCursor : Qt.ArrowCursor
              onClicked: root.itemClicked(parent.modelData)
            }
          }
        }
      }
    }
  }
}
