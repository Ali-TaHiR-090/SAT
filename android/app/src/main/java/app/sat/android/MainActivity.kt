package app.sat.android

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.DocumentsContract
import android.provider.Settings
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo

import android.widget.EditText

import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.RadioGroup
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import app.sat.android.security.CryptoBox
import app.sat.android.service.SatForegroundService
import com.google.android.material.button.MaterialButton
import com.google.android.material.materialswitch.MaterialSwitch
import com.google.android.material.radiobutton.MaterialRadioButton
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

class MainActivity : AppCompatActivity() {

    private val app: SatApplication by lazy { application as SatApplication }

    private lateinit var pairCard: LinearLayout
    private lateinit var pairMacTitle: TextView
    private lateinit var pairSasText: TextView
    private lateinit var allowPairBtn: MaterialButton
    private lateinit var denyPairBtn: MaterialButton

    private lateinit var serverStatusPill: TextView
    private lateinit var serverDetailText: TextView
    private lateinit var serverToggleBtn: MaterialButton

    private lateinit var storageStatusText: TextView
    private lateinit var storageActionBtn: MaterialButton
    private lateinit var storageRevokeBtn: MaterialButton

    private lateinit var allowPairingSwitch: MaterialSwitch
    private lateinit var deviceNameInput: EditText
    private lateinit var pairedContainer: LinearLayout
    private lateinit var transfersContainer: LinearLayout
    private lateinit var batteryStatusText: TextView
    private lateinit var notificationModeGroup: RadioGroup
    private var updatingNotificationRadio = false
    private lateinit var autoStartSwitch: MaterialSwitch

    private var refreshJob: Job? = null
    private val dateFormat = SimpleDateFormat("yyyy-MM-dd HH:mm", Locale.US)

    private val storagePickerLauncher = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val uri: Uri? = result.data?.data
        if (result.resultCode == RESULT_OK && uri != null) {
            val ok = app.safStorage.saveTreeUri(uri)
            if (ok) {
                Toast.makeText(this, "Storage access granted.", Toast.LENGTH_SHORT).show()
                if (!app.serverUiState.value.running) {
                    app.startServer()
                }
            } else {
                Toast.makeText(this, "Could not persist storage permission. Please grant access again.", Toast.LENGTH_LONG).show()
            }
        } else {
            Toast.makeText(this, "Storage access was not granted — SAT needs a storage folder to share.", Toast.LENGTH_LONG).show()
        }
        refreshAll()
    }

    private val notificationPermissionLauncher = registerForActivityResult(ActivityResultContracts.RequestPermission()) {
        refreshAll()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(buildLayout())
        wireActions()
        observeFlows()
    }

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).toInt()

    private fun cardBg(color: Int? = null, radiusDp: Int = 16): GradientDrawable = GradientDrawable().apply {
        shape = GradientDrawable.RECTANGLE
        cornerRadius = dp(radiusDp).toFloat()
        setColor(color ?: ContextCompat.getColor(this@MainActivity, android.R.color.white).let {
            // Use Material surface container tint
            val outValue = android.util.TypedValue()
            theme.resolveAttribute(com.google.android.material.R.attr.colorSurfaceContainerLow, outValue, true)
            if (outValue.resourceId != 0) ContextCompat.getColor(this@MainActivity, outValue.resourceId) else Color.parseColor("#F8FAFC")
        })
    }

    private fun buildCard(title: String, subtitle: String? = null): Pair<LinearLayout, LinearLayout> {
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(18), dp(16), dp(18), dp(16))
            val lp = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            lp.bottomMargin = dp(14)
            layoutParams = lp
            background = cardBg()
            elevation = dp(1).toFloat()
        }
        val tv = TextView(this).apply {
            text = title
            textSize = 17f
            setTypeface(typeface, Typeface.BOLD)
        }
        card.addView(tv)
        if (subtitle != null) {
            card.addView(TextView(this).apply {
                text = subtitle
                textSize = 13f
                alpha = 0.78f
                setPadding(0, dp(4), 0, dp(8))
            })
        } else {
            card.addView(View(this).apply { layoutParams = LinearLayout.LayoutParams(1, dp(10)) })
        }
        return Pair(card, card)
    }

    private fun styledButton(text: String, filled: Boolean = true, onClick: () -> Unit): MaterialButton {
        val btn = MaterialButton(
            this, null,
            if (filled) 0 else com.google.android.material.R.attr.materialButtonOutlinedStyle
        ).apply {
            this.text = text
            isAllCaps = false
            textSize = 14f
            if (filled) {
                setBackgroundColor(Color.parseColor("#2563EB"))
                setTextColor(Color.WHITE)
            }
        }
        btn.setOnClickListener { onClick() }
        val lp = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(48))
        lp.topMargin = dp(8)
        btn.layoutParams = lp
        return btn
    }

    private fun buildLayout(): View {
        val rootScroll = ScrollView(this).apply {
            isFillViewport = true
        }
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(20), dp(16), dp(32))
        }
        rootScroll.addView(root)

        // Brand header
        val headerRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
        val titleCol = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        titleCol.addView(TextView(this).apply {
            text = "SAT"
            textSize = 32f
            setTypeface(typeface, Typeface.BOLD)
            letterSpacing = 0.06f
        })
        titleCol.addView(TextView(this).apply {
            text = "Simple As That — Wireless Drive for Mac"
            textSize = 14f
            alpha = 0.75f
        })
        headerRow.addView(titleCol, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        root.addView(headerRow)

        // Pairing approval card (hidden by default)
        val (pc, pcBody) = buildCard("Pairing approval", "A Mac is requesting to pair with this phone.")
        pairCard = pc
        pairCard.background = cardBg(Color.parseColor("#FEF3C7"))
        (pairCard.getChildAt(0) as? TextView)?.setTextColor(Color.parseColor("#78350F"))
        (pairCard.getChildAt(1) as? TextView)?.setTextColor(Color.parseColor("#78350F"))
        pairMacTitle = TextView(this).apply { textSize = 16f; setTypeface(typeface, Typeface.BOLD); setTextColor(Color.parseColor("#78350F")) }
        pcBody.addView(pairMacTitle)
        pairSasText = TextView(this).apply {
            textSize = 46f
            setTypeface(Typeface.MONOSPACE, Typeface.BOLD)
            gravity = Gravity.CENTER
            setTextColor(Color.parseColor("#92400E"))
            letterSpacing = 0.18f
            setPadding(0, dp(12), 0, dp(12))
        }
        pcBody.addView(pairSasText)
        pcBody.addView(TextView(this).apply {
            text = "Verify that this 6-digit code matches the code on your Mac screen. Never approve a request you did not initiate."
            textSize = 13f
            setTextColor(Color.parseColor("#78350F"))
        })
        val btnRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; setPadding(0, dp(10), 0, 0) }
        allowPairBtn = MaterialButton(this).apply {
            text = "Allow & Pair"
            isAllCaps = false
            setBackgroundColor(Color.parseColor("#16A34A"))
            setTextColor(Color.WHITE)
        }
        denyPairBtn = MaterialButton(this).apply {
            text = "Deny"
            isAllCaps = false
            setBackgroundColor(Color.parseColor("#DC2626"))
            setTextColor(Color.WHITE)
        }
        val lpA = LinearLayout.LayoutParams(0, dp(50), 1f).apply { marginEnd = dp(8) }
        val lpD = LinearLayout.LayoutParams(0, dp(50), 1f).apply { marginStart = dp(8) }
        btnRow.addView(allowPairBtn, lpA)
        btnRow.addView(denyPairBtn, lpD)
        pcBody.addView(btnRow)
        pairCard.visibility = View.GONE
        root.addView(pairCard)

        // Server card
        val (sc, scBody) = buildCard("Wireless Server", null)
        serverStatusPill = TextView(this).apply {
            text = "Stopped"
            textSize = 13f
            setTypeface(typeface, Typeface.BOLD)
            setPadding(dp(10), dp(4), dp(10), dp(4))
        }
        val pillWrap = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        pillWrap.addView(serverStatusPill)
        scBody.addView(pillWrap)
        serverDetailText = TextView(this).apply { textSize = 14f; setPadding(0, dp(10), 0, dp(6)); setLineSpacing(dp(2).toFloat(), 1f) }
        scBody.addView(serverDetailText)
        serverToggleBtn = MaterialButton(this).apply {
            setBackgroundColor(Color.parseColor("#2563EB"))
            setTextColor(Color.WHITE)
        }
        serverToggleBtn.text = "Start Wireless Server"
        serverToggleBtn.isAllCaps = false
        val stLp = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(50)).apply { topMargin = dp(8) }
        scBody.addView(serverToggleBtn, stLp)
        root.addView(sc)

        // Storage card
        val (stc, stcBody) = buildCard(
            "Storage Access",
            "Two ways to share storage on Android 11+:\n• Full Storage (recommended for drive mode): enable 'All files access' on Android's official Settings page to share all folders like DCIM, Download, Documents at once.\n• Scoped SAF folders: add specific folders such as DCIM, Pictures, Movies, Music (Android blocks picking the storage root itself in SAF)."
        )
        storageStatusText = TextView(this).apply { textSize = 14f; setPadding(0, dp(2), 0, dp(6)) }
        stcBody.addView(storageStatusText)
        storageActionBtn = styledButton("Enable Full Storage (All Files Access)", filled = true) { openAllFilesSettings() }
        stcBody.addView(storageActionBtn)
        stcBody.addView(styledButton("Add Folder to Share (SAF Picker)", filled = false) { launchStoragePicker() })
        storageRevokeBtn = styledButton("Clear SAF Folder Shares", filled = false) {
            app.safStorage.clearTreeUri()
            Toast.makeText(this, "Cleared SAF folder shares.", Toast.LENGTH_SHORT).show()
            refreshAll()
        }
        stcBody.addView(storageRevokeBtn)
        root.addView(stc)

        // Security & Pairing settings card
        val (secCard, secBody) = buildCard("Security & Pairing", null)
        allowPairingSwitch = MaterialSwitch(this).apply {
            text = "Allow pairing requests from Macs"
            textSize = 15f
        }
        secBody.addView(allowPairingSwitch)
        secBody.addView(TextView(this).apply {
            text = "New devices still need matching 6-digit verification codes and your explicit Allow tap on this phone. Existing paired Macs can reconnect without re-pairing."
            textSize = 12f
            alpha = 0.75f
            setPadding(0, dp(2), 0, dp(8))
        })
        val nameRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
        deviceNameInput = EditText(this).apply {
            hint = "Advertised device name (default: Samsung Galaxy A25)"
            inputType = EditorInfo.TYPE_CLASS_TEXT
            textSize = 14f
            setText(app.prefs.getString("device_name_override", ""))
        }
        nameRow.addView(deviceNameInput, LinearLayout.LayoutParams(0, dp(52), 1f))
        secBody.addView(nameRow)
        secBody.addView(styledButton("Apply Name (applies on next server start)", filled = false) {
            app.setDeviceNameOverride(deviceNameInput.text.toString().trim())
            Toast.makeText(this, "Saved. Restart server to apply new name.", Toast.LENGTH_SHORT).show()
            refreshAll()
        })
        secBody.addView(TextView(this).apply {
            text = "Paired Macs (tap Revoke to cut off access immediately):"
            textSize = 14f
            setTypeface(typeface, Typeface.BOLD)
            setPadding(0, dp(10), 0, dp(4))
        })
        pairedContainer = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        secBody.addView(pairedContainer)
        root.addView(secCard)

        // Transfers card
        val (tc, tcBody) = buildCard("Active Transfers", "Live transfer progress of files being read from or written to your phone.")
        transfersContainer = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        tcBody.addView(transfersContainer)
        root.addView(tc)

        // Battery & permissions card
        val (bc, bcBody) = buildCard("Reliability & Permissions (Samsung One UI)", null)
        batteryStatusText = TextView(this).apply { textSize = 14f; setPadding(0, 0, 0, dp(4)) }
        bcBody.addView(batteryStatusText)

        bcBody.addView(TextView(this).apply {
            text = "Background notification mode"
            textSize = 14f
            setTypeface(null, Typeface.BOLD)
            setPadding(0, dp(10), 0, dp(2))
        })
        notificationModeGroup = RadioGroup(this).apply { orientation = RadioGroup.VERTICAL }
        val modeOptions = listOf(
            Triple(101, SatForegroundService.NOTIF_MODE_ALWAYS, "Enabled — Always show status notification"),
            Triple(102, SatForegroundService.NOTIF_MODE_AUTO, "Only during transfers (auto progress bar & speed)"),
            Triple(103, SatForegroundService.NOTIF_MODE_NEVER, "Disabled — Never show notification while serving")
        )
        for ((id, key, label) in modeOptions) {
            val rb = MaterialRadioButton(this).apply {
                this.id = id
                text = label
                textSize = 13.5f
                tag = key
                setPadding(0, dp(2), 0, dp(2))
            }
            notificationModeGroup.addView(rb)
        }
        notificationModeGroup.setOnCheckedChangeListener { group, checkedId ->
            if (updatingNotificationRadio) return@setOnCheckedChangeListener
            val rb = group.findViewById<MaterialRadioButton>(checkedId) ?: return@setOnCheckedChangeListener
            val mode = rb.tag as? String ?: return@setOnCheckedChangeListener
            app.prefs.edit().putString(SatForegroundService.KEY_NOTIFICATION_MODE, mode).apply()
            applyNotificationModeToService()
            renderBatteryStatus()
        }
        bcBody.addView(notificationModeGroup)
        bcBody.addView(TextView(this).apply {
            text = "Only during transfers: no notification when idle; when a transfer runs, a notification appears with a progress bar and live speed, then hides when finished.\nDisabled: runs without a notification in the shade.\nPairing requests always notify. Android may still list SAT under System Settings → Running services (OS rule)."
            textSize = 12f
            alpha = 0.78f
            setPadding(0, dp(4), 0, dp(8))
        })
        bcBody.addView(styledButton("Exempt from Battery Optimization", filled = true) {
            try {
                val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName"))
                startActivity(intent)
            } catch (_: ActivityNotFoundException) {
                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
            }
        })
        bcBody.addView(styledButton("Open App Battery Settings", filled = false) {
            try {
                startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
            } catch (_: Exception) { }
        })
        bcBody.addView(TextView(this).apply {
            text = "Samsung One UI 9 settings for reliable wireless transfers:\n1. Tap 'Exempt from Battery Optimization' (recommended for Only-during-transfers / Never notification modes).\n2. Optional: Settings → Battery → Background usage limits → add SAT to 'Never sleeping apps'.\n3. Server runs in background; choose above how notifications appear."
            textSize = 12f
            alpha = 0.8f
            setPadding(0, dp(8), 0, dp(8))
        })
        if (Build.VERSION.SDK_INT >= 33) {
            bcBody.addView(styledButton("Manage System Notification Permission", filled = false) {
                val granted = ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) == android.content.pm.PackageManager.PERMISSION_GRANTED
                if (granted) {
                    try {
                        startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                            putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                        })
                    } catch (_: Exception) { }
                } else {
                    notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                }
            })
        }
        autoStartSwitch = MaterialSwitch(this).apply {
            text = "Automatically start server at phone boot"
            textSize = 14f
        }
        bcBody.addView(autoStartSwitch)
        root.addView(bc)

        return rootScroll
    }

    private fun wireActions() {
        allowPairBtn.setOnClickListener {
            val cur = app.pairingCoordinator.pending.value
            if (cur != null) {
                app.pairingCoordinator.respond(cur.requestId, true)
                app.notifyPairedChanged()
                Toast.makeText(this, "Pairing allowed.", Toast.LENGTH_SHORT).show()
            }
        }
        denyPairBtn.setOnClickListener {
            val cur = app.pairingCoordinator.pending.value
            if (cur != null) app.pairingCoordinator.respond(cur.requestId, false)
        }
        serverToggleBtn.setOnClickListener {
            if (app.serverUiState.value.running) {
                app.stopServer()
            } else {
                if (!app.activeStorage().hasStorageAccess()) {
                    Toast.makeText(this, "Enable Full Storage or add a SAF folder first.", Toast.LENGTH_LONG).show()
                    openAllFilesSettings()
                } else {
                    app.startServer()
                }
            }
            rootRefreshSoon()
        }
        allowPairingSwitch.setOnCheckedChangeListener { _, checked ->
            app.setAllowPairing(checked)
        }
        autoStartSwitch.setOnCheckedChangeListener { _, checked ->
            app.prefs.edit().putBoolean("auto_start_on_boot", checked).apply()
        }
    }

    private fun launchStoragePicker() {
        val initialUri = DocumentsContract.buildDocumentUri("com.android.externalstorage.documents", "primary:")
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
            addFlags(Intent.FLAG_GRANT_PREFIX_URI_PERMISSION)
            putExtra(DocumentsContract.EXTRA_INITIAL_URI, initialUri)
        }
        try {
            storagePickerLauncher.launch(intent)
        } catch (e: ActivityNotFoundException) {
            Toast.makeText(this, "No folder picker available on this device.", Toast.LENGTH_LONG).show()
        }
    }

    private fun observeFlows() {
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                launch {
                    app.pairingCoordinator.pending.collectLatest { req ->
                        if (req != null) {
                            pairCard.visibility = View.VISIBLE
                            pairMacTitle.text = "Mac '${req.macName}' wants to pair"
                            pairSasText.text = req.sas
                        } else {
                            pairCard.visibility = View.GONE
                        }
                    }
                }
                launch {
                    app.serverUiState.collectLatest { state -> renderServerState(state) }
                }
                launch {
                    app.allowPairing.collectLatest { allow ->
                        if (allowPairingSwitch.isChecked != allow) allowPairingSwitch.isChecked = allow
                    }
                }
                launch {
                    app.pairedVersion.collectLatest { renderPairedMacs() }
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        refreshAll()
        refreshJob?.cancel()
        refreshJob = lifecycleScope.launch {
            while (true) {
                delay(1_000L)
                renderTransfers()
                renderBatteryStatus()
            }
        }
    }

    override fun onPause() {
        super.onPause()
        refreshJob?.cancel()
        refreshJob = null
    }

    private fun rootRefreshSoon() {
        lifecycleScope.launch {
            delay(300)
            refreshAll()
        }
    }

    private fun refreshAll() {
        renderStorageStatus()
        renderPairedMacs()
        renderTransfers()
        renderBatteryStatus()
        if (!app.serverUiState.value.running) {
            val st = app.serverUiState.value
            renderServerState(st)
        }
        autoStartSwitch.isChecked = app.prefs.getBoolean("auto_start_on_boot", false)
    }

    private fun renderServerState(state: ServerUiState) {
        if (state.running) {
            serverStatusPill.text = "RUNNING"
            serverStatusPill.setTextColor(Color.parseColor("#166534"))
            val pillBg = GradientDrawable().apply {
                cornerRadius = dp(10).toFloat()
                setColor(Color.parseColor("#DCFCE7"))
            }
            serverStatusPill.background = pillBg
            serverToggleBtn.text = "Stop Wireless Server"
        } else {
            serverStatusPill.text = "STOPPED"
            serverStatusPill.setTextColor(Color.parseColor("#475569"))
            serverStatusPill.background = GradientDrawable().apply {
                cornerRadius = dp(10).toFloat()
                setColor(Color.parseColor("#E2E8F0"))
            }
            serverToggleBtn.text = "Start Wireless Server"
        }

        val live = app.readWifiInfo()
        val liveIp = if (state.wifiIp.isNotBlank()) state.wifiIp else live.first
        val sb = StringBuilder()
        sb.append("Device: ").append(app.deviceDisplayName()).append("\n")
        sb.append("Wi-Fi IP: ").append(if (liveIp.isNotBlank()) liveIp else "Not connected to Wi-Fi").append("\n")
        val liveSsid = state.ssid ?: live.third.second
        if (liveSsid != null) sb.append("Network: ").append(liveSsid).append("\n")
        val liveSpeed = if (state.wifiLinkSpeedMbps > 0) state.wifiLinkSpeedMbps else live.second
        val liveFreq = if (state.wifiFrequencyMhz > 0) state.wifiFrequencyMhz else live.third.first
        if (liveSpeed > 0) {
            sb.append("Wi-Fi link: ").append(liveSpeed).append(" Mbps")
            if (liveFreq > 0) sb.append(" · ").append(liveFreq).append(" MHz")
            sb.append("\n")
        }
        sb.append("Port: ").append(if (state.running) state.port.toString() else "—")
        sb.append("  ·  Bonjour/mDNS: ").append(if (state.mDnsRegistered) "advertising" else "off").append("\n")
        if (state.connectedMacs.isNotEmpty()) {
            sb.append("Connected Macs: ").append(state.connectedMacs.joinToString(", "))
        } else {
            sb.append("Connected Macs: none right now (open SAT on your Mac to discover \"${app.deviceDisplayName()}\")")
        }
        serverDetailText.text = sb.toString()
    }

    private fun renderStorageStatus() {
        val full = android.os.Environment.isExternalStorageManager()
        val active = app.activeStorage()
        val safCount = app.safStorage.treeUriStrings().size
        if (full) {
            storageStatusText.text = "Active mode: Full Shared Storage (All files access ON)\nRoot shared: entire internal storage (/storage/emulated/0)\nSAF extra folder shares: $safCount"
            storageStatusText.setTextColor(Color.parseColor("#22C55E"))
            storageActionBtn.text = "All Files Access ON — Open Settings to Review/Revoke"
        } else if (safCount > 0) {
            storageStatusText.text = "Active mode: Scoped Storage (SAF)\nShared folders: ${app.safStorage.treeUriStrings().joinToString(", ") { android.net.Uri.parse(it).lastPathSegment ?: it }}\nTip: enable All files access above to share everything at once."
            storageStatusText.setTextColor(Color.parseColor("#F59E0B"))
            storageActionBtn.text = "Enable Full Storage (All Files Access)"
        } else {
            storageStatusText.text = "No storage shared yet. Enable Full Storage (recommended) or add SAF folders below."
            storageStatusText.setTextColor(Color.parseColor("#F59E0B"))
            storageActionBtn.text = "Enable Full Storage (All Files Access)"
        }
    }

    private fun openAllFilesSettings() {
        val uri = android.net.Uri.parse("package:$packageName")
        try {
            startActivity(android.content.Intent(android.provider.Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, uri))
        } catch (_: Exception) {
            try {
                startActivity(android.content.Intent(android.provider.Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
            } catch (e: Exception) {
                Toast.makeText(this, "Open Settings > Apps > Special access > All files access for SAT.", Toast.LENGTH_LONG).show()
            }
        }
    }

    private fun renderPairedMacs() {
        if (!::pairedContainer.isInitialized) return
        pairedContainer.removeAllViews()
        val list = app.pairedStore.all()
        if (list.isEmpty()) {
            pairedContainer.addView(TextView(this).apply {
                text = "No Macs paired yet. Open SAT on your Mac and click Pair on this device."
                textSize = 13f
                alpha = 0.75f
            })
            return
        }
        for (m in list) {
            val row = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(0, dp(6), 0, dp(6))
            }
            val info = TextView(this).apply {
                val connected = app.serverUiState.value.connectedMacs.contains(m.name)
                text = "${if (connected) "● " else "○ "}${m.name}\nPaired ${dateFormat.format(Date(m.pairedAtMs))} · Key ${CryptoBox.bytesToHex(m.publicKey32.copyOfRange(0, 4))}"
                textSize = 13f
            }
            row.addView(info, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            val revokeBtn = MaterialButton(this, null, com.google.android.material.R.attr.materialButtonOutlinedStyle).apply {
                text = "Revoke"
                isAllCaps = false
                textSize = 12f
            }
            revokeBtn.setOnClickListener {
                AlertDialog.Builder(this)
                    .setTitle("Revoke ${m.name}?")
                    .setMessage("This Mac will be disconnected immediately and must pair again to access your files.")
                    .setPositiveButton("Revoke") { _, _ ->
                        app.pairedStore.remove(m.installId)
                        app.server?.disconnectMac(m.installId)
                        app.notifyPairedChanged()
                        Toast.makeText(this, "${m.name} revoked.", Toast.LENGTH_SHORT).show()
                    }
                    .setNegativeButton("Cancel", null)
                    .show()
            }
            row.addView(revokeBtn)
            pairedContainer.addView(row)
        }
    }

    private fun renderTransfers() {
        if (!::transfersContainer.isInitialized) return
        transfersContainer.removeAllViews()
        val (active, rateBps, openCount) = app.activeStorage().getTransferSnapshot()
        if (active.isEmpty()) {
            transfersContainer.addView(TextView(this).apply {
                text = if (openCount > 0) "Idle ($openCount open file handles)" else "No active transfers."
                textSize = 13f
                alpha = 0.7f
            })
            return
        }
        val summary = TextView(this).apply {
            text = String.format(Locale.US, "Throughput: %.2f MB/s  ·  %d active transfer(s)", rateBps / (1024.0 * 1024.0), active.size)
            textSize = 13f
            setTypeface(typeface, Typeface.BOLD)
            setPadding(0, 0, 0, dp(6))
        }
        transfersContainer.addView(summary)

        for (t in active.take(8)) {
            val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(0, dp(4), 0, dp(4)) }
            val label = "${t.direction.replaceFirstChar { it.uppercase() }}  ${t.path}"
            col.addView(TextView(this).apply { text = label; textSize = 12f; maxLines = 1 })
            val bar = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
                max = 1000
                progress = if (t.totalBytes > 0) ((t.transferredBytes.coerceAtMost(t.totalBytes) * 1000) / t.totalBytes).toInt() else 500
            }
            col.addView(bar, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(6)))
            col.addView(TextView(this).apply {
                val mbDone = t.transferredBytes / (1024.0 * 1024.0)
                val mbTotal = t.totalBytes / (1024.0 * 1024.0)
                text = if (t.totalBytes > 0) String.format(Locale.US, "%.1f / %.1f MB", mbDone, mbTotal) else String.format(Locale.US, "%.1f MB", mbDone)
                textSize = 11f
                alpha = 0.75f
            })
            transfersContainer.addView(col)
        }
    }

    private fun applyNotificationModeToService() {
        if (!app.serverUiState.value.running) return
        try {
            val i = Intent(this, SatForegroundService::class.java).apply {
                action = SatForegroundService.ACTION_NOTIFICATION_MODE_CHANGED
            }
            startService(i)
        } catch (e: Exception) {
            Toast.makeText(this, "Saved. Mode applies when server restarts (${e.message})", Toast.LENGTH_SHORT).show()
        }
    }

    private fun renderBatteryStatus() {
        if (!::batteryStatusText.isInitialized) return
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        val ignored = pm.isIgnoringBatteryOptimizations(packageName)
        val notifOk = if (Build.VERSION.SDK_INT >= 33) {
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) == android.content.pm.PackageManager.PERMISSION_GRANTED
        } else true
        val mode = app.prefs.getString(
            SatForegroundService.KEY_NOTIFICATION_MODE,
            SatForegroundService.NOTIF_MODE_AUTO
        ) ?: SatForegroundService.NOTIF_MODE_AUTO

        val modeLabel = when (mode) {
            SatForegroundService.NOTIF_MODE_ALWAYS -> "Always show"
            SatForegroundService.NOTIF_MODE_NEVER -> "Never show (hidden)"
            else -> "Only during transfers"
        }

        if (::notificationModeGroup.isInitialized) {
            updatingNotificationRadio = true
            val targetId = when (mode) {
                SatForegroundService.NOTIF_MODE_ALWAYS -> 101
                SatForegroundService.NOTIF_MODE_NEVER -> 103
                else -> 102
            }
            notificationModeGroup.check(targetId)
            updatingNotificationRadio = false
        }

        val batteryLine = if (ignored) {
            "Battery: SAT is exempt from battery optimization (good for background use)."
        } else {
            "Battery: standard battery optimization is ACTIVE — exempt below for reliable hidden background use."
        }
        val hiddenHint = if (mode != SatForegroundService.NOTIF_MODE_ALWAYS && !ignored) {
            "\nTip: use Exempt from Battery Optimization so the server keeps serving without a notification."
        } else ""
        batteryStatusText.text = "$batteryLine\nSystem notification permission: ${if (notifOk) "enabled" else "disabled"} · Mode: $modeLabel$hiddenHint"
    }
}
