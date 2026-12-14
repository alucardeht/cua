$ErrorActionPreference = 'Stop'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[Console]::InputEncoding = $utf8NoBom
[Console]::OutputEncoding = $utf8NoBom
$deskCode = 'using System; using System.Runtime.InteropServices; public class CuaWinDesk { [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr OpenDesktopW(string lpszDesktop, uint dwFlags, bool fInherit, uint dwDesiredAccess); [DllImport("user32.dll")] public static extern bool SetThreadDesktop(IntPtr hDesktop); [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value); }'
try {
    Add-Type -TypeDefinition $deskCode -ErrorAction SilentlyContinue | Out-Null
    try { [void][CuaWinDesk]::SetProcessDpiAwarenessContext([IntPtr](-4)) } catch {}
    $hDesk = [CuaWinDesk]::OpenDesktopW("Default", 0, $false, 0x01FF)
    if ($hDesk -ne [IntPtr]::Zero) { [void][CuaWinDesk]::SetThreadDesktop($hDesk) }
} catch {}
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$script:Walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
$script:Interactive = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
foreach ($r in @('Button','Hyperlink','Edit','ComboBox','CheckBox','RadioButton','MenuItem','TabItem','Slider','ListItem','TreeItem','DataItem','SplitButton')) { [void]$script:Interactive.Add($r) }
$script:Cache = @{}
$script:RidCache = @{}
$script:DocCache = @{}
$script:WalkCacheReq = New-Object System.Windows.Automation.CacheRequest
$script:WalkCacheReq.TreeScope = [System.Windows.Automation.TreeScope]::Element
$script:WalkCacheReq.TreeFilter = [System.Windows.Automation.Automation]::ControlViewCondition
$script:WalkCacheReq.Add([System.Windows.Automation.AutomationElement]::ControlTypeProperty)
$script:WalkCacheReq.Add([System.Windows.Automation.AutomationElement]::BoundingRectangleProperty)
$script:WalkCacheReq.Add([System.Windows.Automation.AutomationElement]::NameProperty)
$script:WalkCacheReq.Add([System.Windows.Automation.AutomationElement]::IsEnabledProperty)
$script:WalkCacheReq.Add([System.Windows.Automation.AutomationElement]::IsPasswordProperty)
$script:WalkCacheReq.Add([System.Windows.Automation.AutomationElement]::NativeWindowHandleProperty)
$script:WalkCacheReq.Add([System.Windows.Automation.AutomationElement]::RuntimeIdProperty)
$script:WalkCacheReq.Add([System.Windows.Automation.SelectionItemPattern]::Pattern)
$script:WalkCacheReq.Add([System.Windows.Automation.SelectionItemPattern]::IsSelectedProperty)
$script:WalkCacheReq.Add([System.Windows.Automation.TogglePattern]::Pattern)
$script:WalkCacheReq.Add([System.Windows.Automation.TogglePattern]::ToggleStateProperty)
$script:WalkCacheReq.Add([System.Windows.Automation.ValuePattern]::Pattern)
$script:WalkCacheReq.Add([System.Windows.Automation.ValuePattern]::ValueProperty)
$script:WalkCacheReq.Add([System.Windows.Automation.InvokePattern]::Pattern)
$script:WalkCacheReq.Add([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
$script:WalkCacheReq.Add([System.Windows.Automation.ExpandCollapsePattern]::ExpandCollapseStateProperty)

function Test-CustomWebDropdownTrigger($el, [string]$ct, $rect, [string]$rawName, [bool]$hasRect, [bool]$offWin, [bool]$useCached) {
    if ($script:Interactive.Contains($ct)) { return $false }
    if ($ct -ne 'Group' -and $ct -ne 'Pane' -and $ct -ne 'Custom') { return $false }
    if (-not $hasRect -or $offWin) { return $false }
    if ($rect.Width -lt 24 -or $rect.Width -gt 460 -or $rect.Height -lt 16 -or $rect.Height -gt 64) { return $false }
    $ecp = $null
    try {
        $hasExp = if ($useCached) { $el.TryGetCachedPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$ecp) } else { $el.TryGetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$ecp) }
        if (-not $hasExp -or $null -eq $ecp) { return $false }
        $state = try { if ($useCached) { [string]$ecp.Cached.ExpandCollapseState } else { [string]$ecp.Current.ExpandCollapseState } } catch { '' }
        if ($state -eq 'LeafNode') { return $false }
        $cleanName = if ($null -ne $rawName) { $rawName.Replace([string][char]0x200B, '').Trim() } else { '' }
        $hasLabel = -not [string]::IsNullOrEmpty($cleanName)
        if (-not $hasLabel) {
            $vp = $null
            try {
                $gotVp = if ($useCached) { $el.TryGetCachedPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp) } else { $el.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp) }
                if ($gotVp -and $null -ne $vp) {
                    $vStr = if ($useCached) { [string]$vp.Cached.Value } else { [string]$vp.Current.Value }
                    if (-not [string]::IsNullOrWhiteSpace($vStr)) { $hasLabel = $true }
                }
            } catch {}
        }
        if (-not $hasLabel) { return $false }
        if ($state -eq 'Expanded' -or $state -eq 'PartiallyExpanded') { return $true }
        $invP = $null
        $hasInv = try { if ($useCached) { $el.TryGetCachedPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$invP) } else { $el.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$invP) } } catch { $false }
        if ($hasInv -and $null -ne $invP) { return $true }
        return ($state -eq 'Collapsed' -and $ct -eq 'Custom')
    } catch { return $false }
}

function Test-RectMovedForScroll($before, $after, [bool]$vertical, [double]$minDelta = 2.0) {
    if ($null -eq $before -or $null -eq $after -or $before.IsEmpty -or $after.IsEmpty) { return $false }
    if ($vertical) {
        return ([Math]::Abs($after.Top - $before.Top) -ge $minDelta -or [Math]::Abs($after.Bottom - $before.Bottom) -ge $minDelta)
    }
    return ([Math]::Abs($after.Left - $before.Left) -ge $minDelta -or [Math]::Abs($after.Right - $before.Right) -ge $minDelta)
}

function Get-RelBounds($el, [int]$rx0, [int]$ry0) {
    try {
        $r = $el.Current.BoundingRectangle
        if ($r.IsEmpty -or [double]::IsInfinity($r.X) -or [double]::IsInfinity($r.Y) -or [double]::IsNaN($r.X) -or $r.Width -le 0 -or $r.Height -le 0) { return $null }
        return @([int]([Math]::Round($r.X) - $rx0), [int]([Math]::Round($r.Y) - $ry0), [int][Math]::Round($r.Width), [int][Math]::Round($r.Height))
    } catch { return $null }
}

function Read-ElemState($el, [string]$ct, [bool]$inTab, [int]$rx0, [int]$ry0, [bool]$full = $false, [bool]$useCached = $false) {
    $sel = $false; $hasSel = $false; $toggle = ''; $val = ''; $isPwd = $false; $focused = $false
    if ($full) {
        try { $focused = [bool]$el.Current.HasKeyboardFocus } catch {}
    }
    $checkSel = $full -or $inTab -or ($ct -eq 'TabItem') -or ($ct -eq 'RadioButton') -or ($ct -eq 'ListItem') -or ($ct -eq 'TreeItem') -or ($ct -eq 'DataItem')
    if ($checkSel) {
        $sp = $null
        try {
            $gotSp = if ($useCached) { $el.TryGetCachedPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$sp) } else { $el.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$sp) }
            if ($gotSp -and $null -ne $sp) {
                $hasSel = $true
                $sel = if ($useCached) { [bool]$sp.Cached.IsSelected } else { [bool]$sp.Current.IsSelected }
            }
        } catch {}
    }
    $checkToggle = $full -or ($ct -eq 'CheckBox') -or ($ct -eq 'Button') -or ($ct -eq 'MenuItem') -or ($ct -eq 'SplitButton')
    if ($checkToggle) {
        $tp = $null
        try {
            $gotTp = if ($useCached) { $el.TryGetCachedPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$tp) } else { $el.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$tp) }
            if ($gotTp -and $null -ne $tp) {
                $toggle = if ($useCached) { [string]$tp.Cached.ToggleState } else { [string]$tp.Current.ToggleState }
                if (-not $hasSel) { $sel = ($toggle -eq 'On') }
            }
        } catch {}
    }
    $checkVal = $full -or ($ct -eq 'Edit') -or ($ct -eq 'ComboBox') -or ($ct -eq 'Slider')
    if ($checkVal) {
        try { $isPwd = if ($useCached) { [bool]$el.Cached.IsPassword } else { [bool]$el.Current.IsPassword } } catch {}
        if (-not $isPwd) {
            $vp = $null
            try {
                $gotVp = if ($useCached) { $el.TryGetCachedPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp) } else { $el.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp) }
                if ($gotVp -and $null -ne $vp) {
                    $val = if ($useCached) { [string]$vp.Cached.Value } else { [string]$vp.Current.Value }
                    $valCap = if ($full) { 8192 } else { 160 }
                    if ($val.Length -gt $valCap) { $val = $val.Substring(0, $valCap) }
                }
            } catch {}
        }
    }
    $b = if ($full) { Get-RelBounds $el $rx0 $ry0 } else { $null }
    return @{ selected = $sel; has_selection = $hasSel; toggle_state = $toggle; value = $val.Trim(); is_password = $isPwd; focused = $focused; bounds = $b }
}

function Build-Entry($el, [string]$ct, $rect, [string]$rawName, [bool]$isEnabled, [int]$nativeHwnd, [string]$rid, [int]$rx0, [int]$ry0, [int]$rw0, [int]$rh0, [bool]$inWeb, [bool]$inTab, [bool]$inTabItem, [bool]$useCached, $seen) {
    if ($rect.IsEmpty -or [double]::IsInfinity($rect.X) -or [double]::IsInfinity($rect.Y) -or [double]::IsNaN($rect.X) -or $rect.Width -lt 6 -or $rect.Height -lt 6) { return $null }
    $rx = [int]([Math]::Round($rect.X) - $rx0); $ry = [int]([Math]::Round($rect.Y) - $ry0)
    $rw = [int][Math]::Round($rect.Width); $rh = [int][Math]::Round($rect.Height)
    if (($rx + $rw -le 0) -or ($ry + $rh -le 0) -or ($rx -ge $rw0) -or ($ry -ge $rh0)) { return $null }
    $bx0 = $rx; $by0 = $ry; $bw0 = $rw; $bh0 = $rh
    if ($bx0 -lt 0) { $bw0 = $bw0 + $bx0; $bx0 = 0 }
    if ($by0 -lt 0) { $bh0 = $bh0 + $by0; $by0 = 0 }
    if (($bx0 + $bw0) -gt $rw0) { $bw0 = $rw0 - $bx0 }
    if (($by0 + $bh0) -gt $rh0) { $bh0 = $rh0 - $by0 }
    if ($bw0 -lt 6 -or $bh0 -lt 6) { return $null }
    $name = $rawName.Replace([string][char]0x200B, '').Replace("`r", ' ').Replace("`n", ' ').Trim()
    if ($ct -eq 'Text') {
        if ($name.Length -lt 2) { return $null }
        $st = @{ selected = $false; has_selection = $false; value = ''; is_password = $false }
    } else {
        $st = Read-ElemState $el $ct $inTab $rx0 $ry0 $false $useCached
    }
    $val = [string]$st.value
    if ($ct -eq 'Hyperlink' -and [string]::IsNullOrEmpty($name) -and [string]::IsNullOrEmpty($val)) { return $null }
    $dedup = "$ct|$name|$val|$([int][Math]::Floor($bx0 / 4))|$([int][Math]::Floor($by0 / 4))"
    if ($seen.Contains($dedup)) { return $null }
    [void]$seen.Add($dedup)
    $isTab = ($ct -eq 'TabItem') -or ($inTab -and (-not $inTabItem) -and ($ct -eq 'RadioButton' -or ($ct -eq 'Button' -and $st.has_selection)))
    return [pscustomobject]@{
        el = $el; role = [string]$ct; label = $name; value = $val
        bounds = @([int]$bx0, [int]$by0, [int]$bw0, [int]$bh0)
        enabled = $isEnabled; selected = [bool]$st.selected
        is_password = [bool]$st.is_password; hwnd = $nativeHwnd
        runtime_id = $rid; in_web_content = [bool]$inWeb; is_tab = [bool]$isTab
    }
}

function Get-NodeSnap($el, [bool]$useCached) {
    $props = if ($useCached) { $el.Cached } else { $el.Current }
    $ct = $props.ControlType.ProgrammaticName -replace '^ControlType\.', ''
    $rid = ''
    try {
        $rawRid = if ($useCached) { $el.GetCachedPropertyValue([System.Windows.Automation.AutomationElement]::RuntimeIdProperty) } else { $el.GetRuntimeId() }
        if ($rawRid -is [System.Array]) { $rid = ($rawRid -join '.') }
    } catch {}
    return [pscustomobject]@{ ct = $ct; rect = $props.BoundingRectangle; name = [string]$props.Name; enabled = [bool]$props.IsEnabled; hwnd = [int]$props.NativeWindowHandle; rid = $rid }
}

function Test-BelongsToHwnd($el, [int64]$targetHwnd) {
    if ($null -eq $el -or $targetHwnd -le 0) { return $false }
    $cur = $el
    for ($d = 0; $d -lt 32 -and $null -ne $cur; $d++) {
        try {
            $nh = [int64]$cur.Current.NativeWindowHandle
            if ($nh -eq $targetHwnd) { return $true }
            $cur = $script:Walker.GetParent($cur)
        } catch { break }
    }
    return $false
}

function Invoke-Extract($req) {
    $hwnd = [int64]$req.hwnd; $rx0 = [int]$req.root_x; $ry0 = [int]$req.root_y
    $rw0 = [int]$req.root_w; $rh0 = [int]$req.root_h
    $maxNodes = if ($req.max_nodes) { [int]$req.max_nodes } else { 3200 }
    $maxElems = if ($req.max_elements) { [int]$req.max_elements } else { 180 }
    $freshlyEnabled = [bool]$req.freshly_enabled
    $prefix = ([string]$hwnd) + ':'
    foreach ($k in @($script:Cache.Keys)) { if ($k.StartsWith($prefix)) { $script:Cache.Remove($k) } }
    foreach ($k in @($script:RidCache.Keys)) { if ($k.StartsWith($prefix)) { $script:RidCache.Remove($k) } }
    $script:DocCache.Remove($prefix)
    $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$hwnd)
    if ($null -eq $root) { return @{ ok = $true; items = @(); all_tabs = @(); has_document = $false } }
    $maxAttempts = if ($freshlyEnabled) { 4 } else { 1 }
    $tabList = New-Object System.Collections.ArrayList
    $chromeCtrl = New-Object System.Collections.ArrayList
    $chromeMenu = New-Object System.Collections.ArrayList
    $docs = New-Object System.Collections.ArrayList
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $visited = 0
    for ($attempt = 0; $attempt -lt $maxAttempts; $attempt++) {
        $tabList.Clear(); $chromeCtrl.Clear(); $chromeMenu.Clear(); $docs.Clear(); $seen.Clear(); $visited = 0; $cPruned = 0
        $q = New-Object System.Collections.Queue
        $q.Enqueue([pscustomobject]@{ el = $root; cached = $false; menu = $false; tab = $false; tabItem = $false; parentTiny = $false })
        while ($q.Count -gt 0 -and $visited -lt 900 -and ($visited + $cPruned) -lt 3600) {
            $cur = $q.Dequeue(); $el = $cur.el
            try {
                $sn = Get-NodeSnap $el ([bool]$cur.cached)
                $ct = $sn.ct
                if ($ct -eq 'MenuBar' -or $ct -eq 'ScrollBar') { continue }
                $r = $sn.rect
                $hasRect = (-not $r.IsEmpty -and -not [double]::IsInfinity($r.X) -and -not [double]::IsInfinity($r.Y) -and -not [double]::IsNaN($r.X))
                $isTiny = ($ct -ne 'Window' -and $ct -ne 'Document') -and ((-not $hasRect) -or $r.Width -le 2 -or $r.Height -le 2)
                $offWin = $hasRect -and (($r.X + $r.Width -le $rx0) -or ($r.Y + $r.Height -le $ry0) -or ($r.X -ge ($rx0 + $rw0)) -or ($r.Y -ge ($ry0 + $rh0)))
                if ([bool]$cur.parentTiny -and ($isTiny -or $offWin)) { $cPruned++; continue }
                $visited++
                if ($ct -eq 'Document') {
                    $dr = if ($hasRect -and $r.Width -gt 0 -and $r.Height -gt 0) { @([int]([Math]::Round($r.X) - $rx0), [int]([Math]::Round($r.Y) - $ry0), [int][Math]::Round($r.Width), [int][Math]::Round($r.Height)) } else { @(0, 0, $rw0, $rh0) }
                    if (($dr[0] + $dr[2] -gt 0) -and ($dr[1] + $dr[3] -gt 0) -and ($dr[0] -lt $rw0) -and ($dr[1] -lt $rh0)) {
                        [void]$docs.Add([pscustomobject]@{ el = $el; rect = $dr })
                    }
                    continue
                }
                $inMenu = [bool]$cur.menu -or ($ct -eq 'Menu')
                $inTab = [bool]$cur.tab -or ($ct -eq 'Tab')
                $inTabItem = [bool]$cur.tabItem -or ($ct -eq 'TabItem')
                if ($script:Interactive.Contains($ct)) {
                    $entry = Build-Entry $el $ct $sn.rect $sn.name $sn.enabled $sn.hwnd $sn.rid $rx0 $ry0 $rw0 $rh0 $false $inTab ([bool]$cur.tabItem) ([bool]$cur.cached) $seen
                    if ($null -ne $entry) {
                        if ($entry.is_tab) { if ($tabList.Count -lt 80) { [void]$tabList.Add($entry) } }
                        elseif ($ct -eq 'MenuItem' -or $inMenu) { if ($chromeMenu.Count -lt 40) { [void]$chromeMenu.Add($entry) } }
                        elseif ($chromeCtrl.Count -lt 60) { [void]$chromeCtrl.Add($entry) }
                    }
                }
                $child = $script:Walker.GetFirstChild($el, $script:WalkCacheReq); $cCount = 0
                while ($null -ne $child -and $cCount -lt 160 -and $q.Count -lt 1600) {
                    $q.Enqueue([pscustomobject]@{ el = $child; cached = $true; menu = $inMenu; tab = $inTab; tabItem = $inTabItem; parentTiny = $isTiny })
                    $child = $script:Walker.GetNextSibling($child, $script:WalkCacheReq); $cCount++
                }
            } catch {}
        }
        $browserNeedsDoc = $freshlyEnabled -and ($tabList.Count -gt 0) -and ($docs.Count -eq 0)
        $emptyWindow = ($docs.Count -eq 0) -and ($tabList.Count -eq 0) -and ($chromeCtrl.Count -eq 0) -and ($visited -lt 8)
        if ((-not $browserNeedsDoc -and -not $emptyWindow) -or $attempt -eq ($maxAttempts - 1)) { break }
        Start-Sleep -Milliseconds 110
    }
    if ($freshlyEnabled -and $docs.Count -gt 0) {
        $firstDoc = $docs[0].el
        for ($w = 0; $w -lt 8; $w++) {
            try { if ($null -ne $script:Walker.GetFirstChild($firstDoc)) { break } } catch {}
            Start-Sleep -Milliseconds 60
        }
    }
    $chromeEntries = New-Object System.Collections.ArrayList
    foreach ($x in $chromeCtrl) { [void]$chromeEntries.Add($x) }
    $remChrome = [Math]::Max(0, 90 - ([Math]::Min($tabList.Count, 24) + $chromeEntries.Count))
    if ($remChrome -gt 0 -and $chromeMenu.Count -gt 0) {
        $mCap = if ($docs.Count -eq 0 -and ($tabList.Count + $chromeEntries.Count) -lt 10) { $remChrome } else { [Math]::Min(10, $remChrome) }
        for ($m = 0; $m -lt [Math]::Min($mCap, $chromeMenu.Count); $m++) { [void]$chromeEntries.Add($chromeMenu[$m]) }
    }
    $mainWeb = New-Object System.Collections.ArrayList; $sidebarWeb = New-Object System.Collections.ArrayList; $mainTexts = New-Object System.Collections.ArrayList
    $promotedRows = New-Object 'System.Collections.Generic.HashSet[string]'
    $nativeRows = New-Object 'System.Collections.Generic.HashSet[string]'
    $wPruned = 0
    $deepestTailChildren = New-Object System.Collections.ArrayList
    $pass2Truncated = $false
    foreach ($docObj in $docs) {
        $docEl = $docObj.el; $dr = $docObj.rect
        $wq = New-Object System.Collections.Queue
        $wq.Enqueue([pscustomobject]@{ el = $docEl; cached = $false; tab = $false; tabItem = $false; parentTiny = $false; parentList = $false; clickRow = $null })
        while ($wq.Count -gt 0 -and $visited -lt $maxNodes -and ($visited + $wPruned) -lt ($maxNodes * 4) -and ([Math]::Min($tabList.Count, 24) + $chromeEntries.Count + $mainWeb.Count) -lt $maxElems) {
            $cur = $wq.Dequeue(); $el = $cur.el
            try {
                $sn = Get-NodeSnap $el ([bool]$cur.cached)
                $ct = $sn.ct
                if ($ct -eq 'ScrollBar') { continue }
                $r = $sn.rect
                $hasRect = (-not $r.IsEmpty -and -not [double]::IsInfinity($r.X) -and -not [double]::IsInfinity($r.Y) -and -not [double]::IsNaN($r.X))
                $isTiny = ($ct -ne 'Document') -and ((-not $hasRect) -or $r.Width -le 2 -or $r.Height -le 2)
                $offWin = $hasRect -and (($r.X + $r.Width -le $rx0) -or ($r.Y + $r.Height -le $ry0) -or ($r.X -ge ($rx0 + $rw0)) -or ($r.Y -ge ($ry0 + $rh0)))
                if ([bool]$cur.parentTiny -and ($isTiny -or $offWin)) { $wPruned++; continue }
                $visited++
                $inTab = [bool]$cur.tab -or ($ct -eq 'Tab')
                $inTabItem = [bool]$cur.tabItem -or ($ct -eq 'TabItem')
                $isList = ($ct -eq 'List' -or $ct -eq 'Menu')
                $nextClickRow = if ($isList) { $null } else { $cur.clickRow }
                if ($null -eq $nextClickRow -and [bool]$cur.parentList -and ($ct -eq 'Group' -or $ct -eq 'Pane' -or $ct -eq 'Custom') -and $hasRect -and (-not $offWin)) {
                    if ($r.Width -ge 20 -and $r.Width -le 600 -and $r.Height -ge 16 -and $r.Height -le 88) {
                        $invP = $null
                        try {
                            $hasInv = if ([bool]$cur.cached) { $el.TryGetCachedPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$invP) } else { $el.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$invP) }
                            if ($hasInv -and $null -ne $invP) {
                                $rKey = "$([int][Math]::Floor(($r.X - $rx0) / 4))|$([int][Math]::Floor(($r.Y - $ry0) / 4))|$([int][Math]::Floor($r.Height / 4))"
                                $nextClickRow = [pscustomobject]@{ el = $el; rect = $r; rid = $sn.rid; hwnd = $sn.hwnd; enabled = $sn.enabled; key = $rKey }
                            }
                        } catch {}
                    }
                }
                $emitCt = $ct
                if (Test-CustomWebDropdownTrigger $el $ct $r $sn.name $hasRect $offWin ([bool]$cur.cached)) {
                    $emitCt = 'ComboBox'
                }
                if ($script:Interactive.Contains($emitCt) -or ($emitCt -eq 'Text')) {
                    $entry = Build-Entry $el $emitCt $sn.rect $sn.name $sn.enabled $sn.hwnd $sn.rid $rx0 $ry0 $rw0 $rh0 $true $inTab ([bool]$cur.tabItem) ([bool]$cur.cached) $seen
                    if ($null -ne $entry) {
                        $promoted = $false
                        if ($null -ne $cur.clickRow) {
                            $rowObj = $cur.clickRow
                            if ($ct -ne 'Text') {
                                [void]$nativeRows.Add($rowObj.key)
                            } elseif ((-not $nativeRows.Contains($rowObj.key)) -and (-not $promotedRows.Contains($rowObj.key)) -and (-not [string]::IsNullOrWhiteSpace($entry.label))) {
                                $rowEntry = Build-Entry $rowObj.el 'MenuItem' $rowObj.rect $entry.label $rowObj.enabled $rowObj.hwnd $rowObj.rid $rx0 $ry0 $rw0 $rh0 $true $false $false $false $seen
                                if ($null -ne $rowEntry) {
                                    [void]$promotedRows.Add($rowObj.key)
                                    $entry = $rowEntry
                                    $promoted = $true
                                }
                            }
                        }
                        $b = $entry.bounds
                        $isLeftSide = (-not $promoted) -and ($dr[2] -gt 960) -and ($ct -eq 'Hyperlink' -or $ct -eq 'Text') -and (($b[0] + $b[2]) -lt ($dr[0] + 240)) -and ($b[1] -gt ($dr[1] + 68))
                        if ($entry.is_tab) { if ($tabList.Count -lt 80) { [void]$tabList.Add($entry) } }
                        elseif ($promoted) { [void]$mainWeb.Add($entry) }
                        elseif ($isLeftSide) { if ($sidebarWeb.Count -lt 40) { [void]$sidebarWeb.Add($entry) } }
                        elseif ($ct -eq 'Text') { if ($mainTexts.Count -lt 50) { [void]$mainTexts.Add($entry) } }
                        else { [void]$mainWeb.Add($entry) }
                    }
                }
                $child = $script:Walker.GetFirstChild($el, $script:WalkCacheReq); $cCount = 0
                $docAllChildren = if ($ct -eq 'Document') { New-Object System.Collections.ArrayList } else { $null }
                $siblingCap = if ($ct -eq 'Document') { 600 } else { 180 }
                while ($null -ne $child -and $cCount -lt $siblingCap) {
                    if ($cCount -lt 180 -and $wq.Count -lt ($maxNodes * 2)) {
                        $wq.Enqueue([pscustomobject]@{ el = $child; cached = $true; tab = $inTab; tabItem = $inTabItem; parentTiny = $isTiny; parentList = $isList; clickRow = $nextClickRow })
                    }
                    if ($null -ne $docAllChildren) {
                        [void]$docAllChildren.Add($child)
                    }
                    $child = $script:Walker.GetNextSibling($child, $script:WalkCacheReq); $cCount++
                }
                if ($null -ne $docAllChildren -and $docAllChildren.Count -gt 0) {
                    $tailOut = New-Object System.Collections.ArrayList
                    $tailStart = [Math]::Max(1, $docAllChildren.Count - 4)
                    for ($ti = $tailStart; $ti -lt $docAllChildren.Count; $ti++) {
                        [void]$tailOut.Add($docAllChildren[$ti])
                    }
                    # Unwrap single-root SPA wrappers (#root / #app) up to 3 levels so modals/portals mounted inside them are rescued too
                    $wrapCur = $docAllChildren[0]
                    for ($wDepth = 0; $wDepth -lt 3; $wDepth++) {
                        try {
                            $wSn = Get-NodeSnap $wrapCur $true
                            if ($wSn.ct -ne 'Group' -and $wSn.ct -ne 'Pane' -and $wSn.ct -ne 'Custom') { break }
                            $wKids = New-Object System.Collections.ArrayList
                            $wk = $script:Walker.GetFirstChild($wrapCur, $script:WalkCacheReq); $wkc = 0
                            while ($null -ne $wk -and $wkc -lt 600) {
                                [void]$wKids.Add($wk)
                                $wk = $script:Walker.GetNextSibling($wk, $script:WalkCacheReq); $wkc++
                            }
                            if ($wKids.Count -eq 1) {
                                $wrapCur = $wKids[0]
                                continue
                            }
                            if ($wKids.Count -gt 1) {
                                $wTailStart = [Math]::Max(1, $wKids.Count - 4)
                                for ($wi = $wTailStart; $wi -lt $wKids.Count; $wi++) {
                                    [void]$tailOut.Add($wKids[$wi])
                                }
                            }
                            break
                        } catch { break }
                    }
                    if ($tailOut.Count -gt 0) {
                        $deepestTailChildren = $tailOut
                    }
                }
            } catch {}
        }
        if ($wq.Count -gt 0) { $pass2Truncated = $true }
    }
    if ($pass2Truncated -and $deepestTailChildren.Count -gt 0) {
        $pq = New-Object System.Collections.Queue
        foreach ($tc in $deepestTailChildren) { $pq.Enqueue([pscustomobject]@{ el = $tc; cached = $true; parentTiny = $false; parentList = $false; clickRow = $null }) }
        $pVisited = 0; $portalInter = New-Object System.Collections.ArrayList
        $pPromotedRows = New-Object 'System.Collections.Generic.HashSet[string]'
        $pNativeRows = New-Object 'System.Collections.Generic.HashSet[string]'
        while ($pq.Count -gt 0 -and $pVisited -lt 450 -and $portalInter.Count -lt 48) {
            $pCur = $pq.Dequeue(); $pEl = $pCur.el
            try {
                $pSn = Get-NodeSnap $pEl ([bool]$pCur.cached)
                $pCt = $pSn.ct
                if ($pCt -eq 'ScrollBar') { continue }
                $pR = $pSn.rect
                $pHasRect = (-not $pR.IsEmpty -and -not [double]::IsInfinity($pR.X) -and -not [double]::IsInfinity($pR.Y) -and -not [double]::IsNaN($pR.X))
                $pTiny = ($pCt -ne 'Document') -and ((-not $pHasRect) -or $pR.Width -le 2 -or $pR.Height -le 2)
                $pOffWin = $pHasRect -and (($pR.X + $pR.Width -le $rx0) -or ($pR.Y + $pR.Height -le $ry0) -or ($pR.X -ge ($rx0 + $rw0)) -or ($pR.Y -ge ($ry0 + $rh0)))
                if ([bool]$pCur.parentTiny -and ($pTiny -or $pOffWin)) { continue }
                $pVisited++
                $pIsList = ($pCt -eq 'List' -or $pCt -eq 'Menu' -or $pCt -eq 'Group' -or $pCt -eq 'Pane')
                $pNextClickRow = if ($pCt -eq 'List' -or $pCt -eq 'Menu') { $null } else { $pCur.clickRow }
                if ($null -eq $pNextClickRow -and [bool]$pCur.parentList -and ($pCt -eq 'Group' -or $pCt -eq 'Pane' -or $pCt -eq 'Custom') -and $pHasRect -and (-not $pOffWin)) {
                    if ($pR.Width -ge 20 -and $pR.Width -le 640 -and $pR.Height -ge 16 -and $pR.Height -le 88) {
                        $pInv = $null
                        try {
                            $pHasInv = if ([bool]$pCur.cached) { $pEl.TryGetCachedPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$pInv) } else { $pEl.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$pInv) }
                            if ($pHasInv -and $null -ne $pInv) {
                                $pKey = "$([int][Math]::Floor(($pR.X - $rx0) / 4))|$([int][Math]::Floor(($pR.Y - $ry0) / 4))|$([int][Math]::Floor($pR.Height / 4))"
                                $pNextClickRow = [pscustomobject]@{ el = $pEl; rect = $pR; rid = $pSn.rid; hwnd = $pSn.hwnd; enabled = $pSn.enabled; key = $pKey }
                            }
                        } catch {}
                    }
                }
                $pEmitCt = $pCt
                if (Test-CustomWebDropdownTrigger $pEl $pCt $pR $pSn.name $pHasRect $pOffWin ([bool]$pCur.cached)) { $pEmitCt = 'ComboBox' }
                if ($script:Interactive.Contains($pEmitCt) -or ($pEmitCt -eq 'Text' -and $null -ne $pCur.clickRow)) {
                    $pEntry = Build-Entry $pEl $pEmitCt $pSn.rect $pSn.name $pSn.enabled $pSn.hwnd $pSn.rid $rx0 $ry0 $rw0 $rh0 $true $false $false ([bool]$pCur.cached) $seen
                    if ($null -ne $pEntry) {
                        if ($null -ne $pCur.clickRow) {
                            $pRowObj = $pCur.clickRow
                            if ($pEmitCt -ne 'Text') {
                                [void]$pNativeRows.Add($pRowObj.key)
                                [void]$portalInter.Add($pEntry)
                            } elseif ((-not $pNativeRows.Contains($pRowObj.key)) -and (-not $pPromotedRows.Contains($pRowObj.key)) -and (-not [string]::IsNullOrWhiteSpace($pEntry.label))) {
                                $pRowEntry = Build-Entry $pRowObj.el 'MenuItem' $pRowObj.rect $pEntry.label $pRowObj.enabled $pRowObj.hwnd $pRowObj.rid $rx0 $ry0 $rw0 $rh0 $true $false $false $false $seen
                                if ($null -ne $pRowEntry) {
                                    [void]$pPromotedRows.Add($pRowObj.key)
                                    [void]$portalInter.Add($pRowEntry)
                                }
                            }
                        } elseif ($pEmitCt -ne 'Text') {
                            [void]$portalInter.Add($pEntry)
                        }
                    }
                }
                $pCh = $script:Walker.GetFirstChild($pEl, $script:WalkCacheReq); $pCc = 0
                while ($null -ne $pCh -and $pCc -lt 120 -and $pq.Count -lt 800) {
                    $pq.Enqueue([pscustomobject]@{ el = $pCh; cached = $true; parentTiny = $pTiny; parentList = $pIsList; clickRow = $pNextClickRow })
                    $pCh = $script:Walker.GetNextSibling($pCh, $script:WalkCacheReq); $pCc++
                }
            } catch {}
        }
        if ($portalInter.Count -gt 0) {
            $mainWeb.InsertRange(0, $portalInter)
        }
    }
    $emittedTabs = New-Object System.Collections.ArrayList
    if ($tabList.Count -le 24) {
        foreach ($tb in $tabList) { [void]$emittedTabs.Add($tb) }
    } else {
        $selIdx = -1
        for ($ti = 0; $ti -lt $tabList.Count; $ti++) { if ($tabList[$ti].selected) { $selIdx = $ti; break } }
        $startIdx = if ($selIdx -ge 0) { [Math]::Max(0, [Math]::Min($selIdx - 12, $tabList.Count - 24)) } else { 0 }
        for ($ti = $startIdx; $ti -lt [Math]::Min($tabList.Count, $startIdx + 24); $ti++) { [void]$emittedTabs.Add($tabList[$ti]) }
    }
    $allInter = New-Object System.Collections.ArrayList
    foreach ($bucket in @($emittedTabs, $chromeEntries, $mainWeb, $sidebarWeb)) { foreach ($it in $bucket) { [void]$allInter.Add($it) } }
    $filteredTexts = New-Object System.Collections.ArrayList
    foreach ($st in $mainTexts) {
        $sl = if ($st.value) { $st.value } else { $st.label }
        $sb = $st.bounds; $scx = $sb[0] + ($sb[2] / 2.0); $scy = $sb[1] + ($sb[3] / 2.0); $dup = $false
        foreach ($inter in $allInter) {
            $il = if ($inter.label) { $inter.label } else { $inter.value }
            if (-not [string]::IsNullOrEmpty($sl) -and ($il -eq $sl -or $il.Contains($sl))) {
                $ib = $inter.bounds
                if (($scx -ge ($ib[0] - 4) -and $scx -le ($ib[0] + $ib[2] + 4) -and $scy -ge ($ib[1] - 4) -and $scy -le ($ib[1] + $ib[3] + 4)) -or ([Math]::Abs($ib[0] - $sb[0]) -lt 28 -and [Math]::Abs($ib[1] - $sb[1]) -lt 18)) {
                    $dup = $true; break
                }
            }
        }
        if (-not $dup) { [void]$filteredTexts.Add($st) }
    }
    $combined = New-Object System.Collections.ArrayList
    foreach ($bucket in @($emittedTabs, $chromeEntries, $mainWeb, $filteredTexts, $sidebarWeb)) {
        foreach ($it in $bucket) { if ($combined.Count -ge $maxElems) { break }; [void]$combined.Add($it) }
        if ($combined.Count -ge $maxElems) { break }
    }
    $outList = New-Object System.Collections.ArrayList
    $idx = 0
    foreach ($it in $combined) {
        $idx++; $eid = 'e' + [string]$idx; $script:Cache[$prefix + $eid] = $it.el
        if ($it.runtime_id) { $script:RidCache[$prefix + $it.runtime_id] = $it.el }
        [void]$outList.Add([pscustomobject]@{
            id = $eid; role = $it.role; label = $it.label; value = $it.value; bounds = $it.bounds
            enabled = $it.enabled; selected = $it.selected; is_password = $it.is_password
            hwnd = $it.hwnd; runtime_id = $it.runtime_id; in_web_content = $it.in_web_content; is_tab = $it.is_tab
        })
    }
    $allTabsOut = New-Object System.Collections.ArrayList
    $tIdx = 0
    foreach ($tb in $tabList) {
        $tIdx++; $tid = 't' + [string]$tIdx
        if (-not $script:Cache.ContainsKey($prefix + $tid)) { $script:Cache[$prefix + $tid] = $tb.el }
        if ($tb.runtime_id -and (-not $script:RidCache.ContainsKey($prefix + $tb.runtime_id))) { $script:RidCache[$prefix + $tb.runtime_id] = $tb.el }
        [void]$allTabsOut.Add([pscustomobject]@{
            id = $tid; role = $tb.role; label = $tb.label; value = $tb.value; bounds = $tb.bounds
            enabled = $tb.enabled; selected = $tb.selected; is_password = $false
            hwnd = $tb.hwnd; runtime_id = $tb.runtime_id; in_web_content = $tb.in_web_content; is_tab = $true
        })
    }
    if ($docs.Count -gt 0) {
        $script:DocCache[$prefix] = $docs[0]
    }
    return @{ ok = $true; items = $outList.ToArray(); all_tabs = $allTabsOut.ToArray(); has_document = ($docs.Count -gt 0) }
}

function Test-UiaRoleMatch([string]$ct, [string]$filter, [bool]$relaxButtonPopup = $true) {
    if ([string]::IsNullOrWhiteSpace($filter)) { return $true }
    $rf = $filter.Trim().ToLowerInvariant()
    if ($rf.StartsWith('controltype.')) { $rf = $rf.Substring(12) }
    if ($rf.StartsWith('ax') -and $rf.Length -gt 2) { $rf = $rf.Substring(2) }
    $c = ($ct -replace '^ControlType\.', '').Trim().ToLowerInvariant()
    if ($c -eq $rf) { return $true }
    switch ($rf) {
        'button' {
            if ($c -in @('button', 'splitbutton', 'menuitem', 'menubutton')) { return $true }
            if ($relaxButtonPopup -and $c -in @('combobox', 'popupbutton')) { return $true }
            return $false
        }
        'input' { return ($c -in @('edit', 'textbox', 'textfield', 'textarea', 'searchfield', 'document', 'combobox')) }
        'textbox' { return ($c -in @('edit', 'textbox', 'textfield', 'textarea', 'searchfield')) }
        'textfield' { return ($c -in @('edit', 'textbox', 'textfield', 'textarea', 'searchfield')) }
        'textarea' { return ($c -in @('edit', 'textbox', 'textfield', 'textarea', 'document')) }
        'searchfield' { return ($c -in @('edit', 'textbox', 'textfield', 'searchfield', 'combobox')) }
        'edit' { return ($c -in @('edit', 'textbox', 'textfield', 'textarea', 'searchfield')) }
        'link' { return ($c -in @('hyperlink', 'link')) }
        'hyperlink' { return ($c -in @('hyperlink', 'link')) }
        'checkbox' { return ($c -in @('checkbox', 'checkbutton')) }
        'radio' { return ($c -in @('radiobutton', 'radio')) }
        'radiobutton' { return ($c -in @('radiobutton', 'radio')) }
        'combobox' { return ($c -in @('combobox', 'popupbutton', 'menubutton', 'dropdown', 'select')) }
        'select' { return ($c -in @('combobox', 'popupbutton', 'menubutton', 'dropdown', 'select')) }
        'dropdown' { return ($c -in @('combobox', 'popupbutton', 'menubutton', 'dropdown', 'select')) }
        'tab' { return ($c -in @('tabitem', 'tab')) }
        'tabitem' { return ($c -in @('tabitem', 'tab')) }
        'text' { return ($c -in @('text', 'statictext', 'heading')) }
        'list' { return ($c -in @('list', 'listitem')) }
        default { return $false }
    }
}

function Get-OffscreenDirection([double]$rx, [double]$ry, [double]$rw, [double]$rh, [double]$vpL, [double]$vpT, [double]$vpR, [double]$vpB) {
    if ($rh -le 2.0) {
        if ($ry -ge ($vpB - 6.0)) { return 'below' }
        if (($ry + $rh) -le ($vpT + 6.0)) { return 'above' }
    }
    if ($rw -le 2.0) {
        if ($rx -ge ($vpR - 6.0)) { return 'right' }
        if (($rx + $rw) -le ($vpL + 6.0)) { return 'left' }
    }
    if ($ry -ge ($vpB - 4.0)) { return 'below' }
    if (($ry + $rh) -le ($vpT + 4.0)) { return 'above' }
    if ($rx -ge ($vpR - 4.0)) { return 'right' }
    if (($rx + $rw) -le ($vpL + 4.0)) { return 'left' }
    if (($rx + $rw) -gt $vpL -and ($ry + $rh) -gt $vpT -and $rx -lt $vpR -and $ry -lt $vpB) { return 'in_view' }
    return 'below'
}

function Get-SearchStartRoot([int64]$hwnd, [int]$rx0, [int]$ry0, [int]$rw0, [int]$rh0) {
    $prefix = ([string]$hwnd) + ':'
    $vpL = 0.0; $vpT = 0.0; $vpR = [double]$rw0; $vpB = [double]$rh0
    if ($script:DocCache.ContainsKey($prefix)) {
        $docObj = $script:DocCache[$prefix]
        try {
            $dEl = $docObj.el
            $dRect = $dEl.Current.BoundingRectangle
            if (-not $dRect.IsEmpty -and $dRect.Width -gt 20 -and $dRect.Height -gt 20) {
                $vpL = [Math]::Max(0.0, [double]($dRect.X - $rx0))
                $vpT = [Math]::Max(0.0, [double]($dRect.Y - $ry0))
                $vpR = [Math]::Min([double]$rw0, [double]($dRect.Right - $rx0))
                $vpB = [Math]::Min([double]$rh0, [double]($dRect.Bottom - $ry0))
            }
            return [pscustomobject]@{ root = $dEl; vpL = $vpL; vpT = $vpT; vpR = $vpR; vpB = $vpB }
        } catch {
            $script:DocCache.Remove($prefix)
        }
    }
    $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$hwnd)
    if ($null -eq $root) { return $null }
    # Quick bounded scan for a Document subtree inside browser windows
    $dq = New-Object System.Collections.Queue
    $dq.Enqueue([pscustomobject]@{ el = $root; cached = $false })
    $dVis = 0
    while ($dq.Count -gt 0 -and $dVis -lt 320) {
        $cur = $dq.Dequeue(); $el = $cur.el; $dVis++
        try {
            $ct = if ([bool]$cur.cached) { $el.Cached.ControlType.ProgrammaticName -replace '^ControlType\.', '' } else { $el.Current.ControlType.ProgrammaticName -replace '^ControlType\.', '' }
            if ($ct -eq 'Document') {
                $dRect = if ([bool]$cur.cached) { $el.Cached.BoundingRectangle } else { $el.Current.BoundingRectangle }
                if (-not $dRect.IsEmpty -and $dRect.Width -gt 20 -and $dRect.Height -gt 20) {
                    $vpL = [Math]::Max(0.0, [double]($dRect.X - $rx0))
                    $vpT = [Math]::Max(0.0, [double]($dRect.Y - $ry0))
                    $vpR = [Math]::Min([double]$rw0, [double]($dRect.Right - $rx0))
                    $vpB = [Math]::Min([double]$rh0, [double]($dRect.Bottom - $ry0))
                }
                $script:DocCache[$prefix] = [pscustomobject]@{ el = $el; rect = @([int]$vpL, [int]$vpT, [int]($vpR - $vpL), [int]($vpB - $vpT)) }
                return [pscustomobject]@{ root = $el; vpL = $vpL; vpT = $vpT; vpR = $vpR; vpB = $vpB }
            }
            if ($ct -eq 'MenuBar' -or $ct -eq 'ScrollBar') { continue }
            $ch = $script:Walker.GetFirstChild($el, $script:WalkCacheReq); $cc = 0
            while ($null -ne $ch -and $cc -lt 80 -and $dq.Count -lt 600) {
                $dq.Enqueue([pscustomobject]@{ el = $ch; cached = $true })
                $ch = $script:Walker.GetNextSibling($ch, $script:WalkCacheReq); $cc++
            }
        } catch {}
    }
    return [pscustomobject]@{ root = $root; vpL = $vpL; vpT = $vpT; vpR = $vpR; vpB = $vpB }
}

function Find-OffscreenNodes([int64]$hwnd, [int]$rx0, [int]$ry0, [int]$rw0, [int]$rh0, [string]$query, [string]$role, [int]$maxMatches = 8) {
    $qNorm = if ($null -ne $query) { $query.Trim().ToLowerInvariant() } else { '' }
    if ([string]::IsNullOrEmpty($qNorm)) { return @() }
    $startInfo = Get-SearchStartRoot $hwnd $rx0 $ry0 $rw0 $rh0
    if ($null -eq $startInfo) { return @() }
    $q = New-Object System.Collections.Queue
    $q.Enqueue([pscustomobject]@{ el = $startInfo.root; cached = $false })
    $visited = 0
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $hits = New-Object System.Collections.ArrayList
    while ($q.Count -gt 0 -and $visited -lt 2200 -and $hits.Count -lt $maxMatches) {
        $cur = $q.Dequeue(); $el = $cur.el; $visited++
        try {
            $sn = Get-NodeSnap $el ([bool]$cur.cached)
            $ct = $sn.ct
            if ($ct -eq 'ScrollBar' -or $ct -eq 'MenuBar') { continue }
            $r = $sn.rect
            $hasRect = (-not $r.IsEmpty -and -not [double]::IsInfinity($r.X) -and -not [double]::IsInfinity($r.Y) -and -not [double]::IsNaN($r.X))
            if ($hasRect -and ([Math]::Max($r.Width, $r.Height) -ge 4.0) -and ([Math]::Min($r.Width, $r.Height) -ge 1.0)) {
                if ($script:Interactive.Contains($ct) -or $ct -eq 'Text') {
                    $cleanName = $sn.name.Replace([string][char]0x200B, '').Replace("`r", ' ').Replace("`n", ' ').Trim()
                    $cleanVal = ''
                    if ($ct -eq 'Edit' -or $ct -eq 'ComboBox') {
                        $vp = $null
                        try {
                            $gotVp = if ([bool]$cur.cached) { $el.TryGetCachedPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp) } else { $el.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp) }
                            if ($gotVp -and $null -ne $vp) {
                                $cleanVal = (if ([bool]$cur.cached) { [string]$vp.Cached.Value } else { [string]$vp.Current.Value }).Trim()
                            }
                        } catch {}
                    }
                    $lblLow = $cleanName.ToLowerInvariant()
                    $valLow = $cleanVal.ToLowerInvariant()
                    if ($lblLow.Contains($qNorm) -or $valLow.Contains($qNorm)) {
                        if (Test-UiaRoleMatch $ct $role $true) {
                            $relX = [double]($r.X - $rx0); $relY = [double]($r.Y - $ry0)
                            $dir = Get-OffscreenDirection $relX $relY $r.Width $r.Height $startInfo.vpL $startInfo.vpT $startInfo.vpR $startInfo.vpB
                            $dedup = "$ct|$cleanName|$cleanVal|$([int][Math]::Floor($relX / 8))|$([int][Math]::Floor($relY / 8))"
                            if (-not $seen.Contains($dedup)) {
                                [void]$seen.Add($dedup)
                                $score = 0
                                if ($lblLow -eq $qNorm -or $valLow -eq $qNorm) { $score += 100 }
                                elseif ($lblLow.StartsWith($qNorm) -or $valLow.StartsWith($qNorm)) { $score += 70 }
                                else { $score += 50 }
                                if ($ct -ne 'Text') { $score += 12 }
                                if ($sn.enabled) { $score += 4 }
                                [void]$hits.Add([pscustomobject]@{
                                    el = $el; role = $ct; label = $cleanName; value = $cleanVal
                                    bounds = @([int][Math]::Round($relX), [int][Math]::Round($relY), [int][Math]::Round($r.Width), [int][Math]::Round($r.Height))
                                    direction = $dir; runtime_id = $sn.rid; score = $score
                                })
                            }
                        }
                    }
                }
            }
            $ch = $script:Walker.GetFirstChild($el, $script:WalkCacheReq); $cc = 0
            while ($null -ne $ch -and $cc -lt 180 -and $q.Count -lt 4000) {
                $q.Enqueue([pscustomobject]@{ el = $ch; cached = $true })
                $ch = $script:Walker.GetNextSibling($ch, $script:WalkCacheReq); $cc++
            }
        } catch {}
    }
    if ($hits.Count -gt 1) {
        return @($hits | Sort-Object -Property score -Descending)
    }
    return $hits.ToArray()
}

function Invoke-SearchOffscreenOp($req) {
    $hwnd = [int64]$req.hwnd; $rx0 = [int]$req.root_x; $ry0 = [int]$req.root_y
    $rw0 = [int]$req.root_w; $rh0 = [int]$req.root_h
    $query = [string]$req.query; $role = [string]$req.role
    $maxM = if ($req.max_matches) { [int]$req.max_matches } else { 8 }
    $found = @(Find-OffscreenNodes $hwnd $rx0 $ry0 $rw0 $rh0 $query $role $maxM)
    $out = New-Object System.Collections.ArrayList
    foreach ($h in $found) {
        [void]$out.Add([pscustomobject]@{
            role = $h.role; label = $h.label; value = $h.value
            bounds = $h.bounds; direction = $h.direction; runtime_id = $h.runtime_id
        })
    }
    return @{ ok = $true; matches = $out.ToArray() }
}

function Invoke-ScrollToOp($req) {
    $hwnd = [int64]$req.hwnd; $rx0 = [int]$req.root_x; $ry0 = [int]$req.root_y
    $rw0 = [int]$req.root_w; $rh0 = [int]$req.root_h
    $query = [string]$req.query; $role = [string]$req.role
    $nth = if ($null -ne $req.nth) { [int]$req.nth } else { 0 }
    $found = @(Find-OffscreenNodes $hwnd $rx0 $ry0 $rw0 $rh0 $query $role 8)
    if ($found.Count -eq 0) {
        return @{ ok = $false; tier = 'target_not_found' }
    }
    $pickIdx = if ($nth -ge 0 -and $nth -lt $found.Count) { $nth } else { 0 }
    $hit = $found[$pickIdx]
    $target = $hit.el
    $startInfo = Get-SearchStartRoot $hwnd $rx0 $ry0 $rw0 $rh0
    if ($hit.direction -eq 'in_view') {
        return @{ ok = $true; tier = 'already_in_view'; bounds = $hit.bounds; direction = 'in_view'; runtime_id = $hit.runtime_id }
    }
    $beforeRect = try { $target.Current.BoundingRectangle } catch { $null }
    $scrolled = $false
    $sip = $null
    try {
        if ($target.TryGetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern, [ref]$sip)) {
            $sip.ScrollIntoView()
            Start-Sleep -Milliseconds 65
            $afterRect = try { $target.Current.BoundingRectangle } catch { $null }
            $movedV = Test-RectMovedForScroll $beforeRect $afterRect $true 2.0
            $movedH = Test-RectMovedForScroll $beforeRect $afterRect $false 2.0
            $afterRel = Get-RelBounds $target $rx0 $ry0
            $afterDir = $hit.direction
            if ($null -ne $afterRel -and $null -ne $startInfo) {
                $afterDir = Get-OffscreenDirection ([double]$afterRel[0]) ([double]$afterRel[1]) ([double]$afterRel[2]) ([double]$afterRel[3]) $startInfo.vpL $startInfo.vpT $startInfo.vpR $startInfo.vpB
            }
            if ($afterDir -eq 'in_view' -or $movedV -or $movedH) {
                $outBounds = if ($null -ne $afterRel) { $afterRel } else { $hit.bounds }
                return @{ ok = $true; tier = 'tier1_uia_scroll_to'; bounds = $outBounds; direction = $afterDir; runtime_id = $hit.runtime_id }
            }
        }
    } catch {}
    $finalRel = Get-RelBounds $target $rx0 $ry0
    $fallbackBounds = if ($null -ne $finalRel) { $finalRel } else { $hit.bounds }
    return @{ ok = $false; tier = 'scroll_to_no_move'; bounds = $fallbackBounds; direction = $hit.direction; runtime_id = $hit.runtime_id }
}

function Invoke-ScrollOp($req) {
    $hwnd = [int64]$req.hwnd; $eid = [string]$req.eid; $rx0 = [int]$req.root_x; $ry0 = [int]$req.root_y
    $rw0 = [int]$req.root_w; $rh0 = [int]$req.root_h; $absX = [double]$req.abs_x; $absY = [double]$req.abs_y
    $dy = [int]$req.dy_lines; $dx = [int]$req.dx_lines
    $seed = $null
    if ($eid -and $script:Cache.ContainsKey(([string]$hwnd) + ':' + $eid)) { $seed = $script:Cache[([string]$hwnd) + ':' + $eid] }
    if ($null -eq $seed) {
        try {
            $cand = [System.Windows.Automation.AutomationElement]::FromPoint((New-Object System.Windows.Point($absX, $absY)))
            if ($null -ne $cand -and (Test-BelongsToHwnd $cand $hwnd)) {
                $seed = $cand
            }
        } catch {}
    }
    $cur = $seed
    for ($d = 0; $d -lt 16 -and $null -ne $cur; $d++) {
        try {
            $sp = $null
            if ($cur.TryGetCurrentPattern([System.Windows.Automation.ScrollPattern]::Pattern, [ref]$sp)) {
                $vOk = ($dy -ne 0) -and [bool]$sp.Current.VerticallyScrollable
                $hOk = ($dx -ne 0) -and [bool]$sp.Current.HorizontallyScrollable
                if ($vOk -or $hOk) {
                    $beforeV = [double]$sp.Current.VerticalScrollPercent; $beforeH = [double]$sp.Current.HorizontalScrollPercent
                    $vAmt = [System.Windows.Automation.ScrollAmount]::NoAmount; $hAmt = [System.Windows.Automation.ScrollAmount]::NoAmount
                    if ($vOk) { $vAmt = if ($dy -lt 0) { if ([Math]::Abs($dy) -ge 6) { [System.Windows.Automation.ScrollAmount]::LargeIncrement } else { [System.Windows.Automation.ScrollAmount]::SmallIncrement } } else { if ([Math]::Abs($dy) -ge 6) { [System.Windows.Automation.ScrollAmount]::LargeDecrement } else { [System.Windows.Automation.ScrollAmount]::SmallDecrement } } }
                    if ($hOk) { $hAmt = if ($dx -lt 0) { if ([Math]::Abs($dx) -ge 6) { [System.Windows.Automation.ScrollAmount]::LargeIncrement } else { [System.Windows.Automation.ScrollAmount]::SmallIncrement } } else { if ([Math]::Abs($dx) -ge 6) { [System.Windows.Automation.ScrollAmount]::LargeDecrement } else { [System.Windows.Automation.ScrollAmount]::SmallDecrement } } }
                    $reps = if ([Math]::Max([Math]::Abs($dy), [Math]::Abs($dx)) -ge 6) { 1 } else { [Math]::Max(1, [Math]::Min(4, [int][Math]::Ceiling([Math]::Max([Math]::Abs($dy), [Math]::Abs($dx)) / 2.0))) }
                    for ($r = 0; $r -lt $reps; $r++) { $sp.Scroll($hAmt, $vAmt) }
                    if ([Math]::Abs([double]$sp.Current.VerticalScrollPercent - $beforeV) -gt 0.01 -or [Math]::Abs([double]$sp.Current.HorizontalScrollPercent - $beforeH) -gt 0.01) {
                        return @{ ok = $true; tier = 'tier1_uia_scroll_pattern' }
                    }
                }
            }
        } catch {}
        try { $cur = $script:Walker.GetParent($cur) } catch { $cur = $null }
    }
    $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$hwnd)
    if ($null -eq $root) { return @{ ok = $false; tier = 'uia_scroll_miss' } }
    $box = $null; $cur = $seed
    for ($d = 0; $d -lt 24 -and $null -ne $cur; $d++) {
        try {
            $ct = $cur.Current.ControlType.ProgrammaticName -replace '^ControlType\.', ''
            if ($ct -eq 'List' -or $ct -eq 'Tree' -or $ct -eq 'DataGrid') { $box = $cur; break }
            if ($ct -eq 'Pane' -or $ct -eq 'Group') {
                $spCheck = $null
                if ($cur.TryGetCurrentPattern([System.Windows.Automation.ScrollPattern]::Pattern, [ref]$spCheck)) {
                    $cr = $cur.Current.BoundingRectangle
                    if (-not $cr.IsEmpty -and $cr.Width -ge 60 -and $cr.Height -ge 60 -and ($cr.Width * $cr.Height) -ge 15000) {
                        $box = $cur; break
                    }
                }
            }
            if ($ct -eq 'Document') { $box = $cur; break }
            $cur = $script:Walker.GetParent($cur)
        } catch { break }
    }
    if ($null -eq $box) { $box = $root }
    $dir = if ([Math]::Abs($dy) -ge [Math]::Abs($dx) -and $dy -ne 0) { if ($dy -lt 0) { 'down' } else { 'up' } } elseif ($dx -ne 0) { if ($dx -lt 0) { 'right' } else { 'left' } } else { return @{ ok = $false; tier = 'uia_scroll_noop' } }
    $vertical = ($dir -eq 'up' -or $dir -eq 'down')
    $dist = [Math]::Max(1, [Math]::Max([Math]::Abs($dy), [Math]::Abs($dx))) * 52.0
    $vpL = [double]$rx0; $vpT = [double]$ry0; $vpR = [double]($rx0 + $rw0); $vpB = [double]($ry0 + $rh0)
    try {
        $br = $box.Current.BoundingRectangle
        if (-not $br.IsEmpty -and $br.Width -gt 20 -and $br.Height -gt 20) { $vpL = [Math]::Max($vpL, $br.Left); $vpT = [Math]::Max($vpT, $br.Top); $vpR = [Math]::Min($vpR, $br.Right); $vpB = [Math]::Min($vpB, $br.Bottom) }
    } catch {}
    $bestSip = $null; $bestNode = $null; $bestScore = [double]::MaxValue
    $anchorEl = $null; $bestAnchorDist = [double]::MaxValue
    $rq = New-Object System.Collections.Queue; $rq.Enqueue([pscustomobject]@{ el = $box; cached = $false }); $vis = 0
    while ($rq.Count -gt 0 -and $vis -lt 500) {
        $item = $rq.Dequeue(); $n = $item.el; $vis++
        try {
            $nr = if ($item.cached) { $n.Cached.BoundingRectangle } else { $n.Current.BoundingRectangle }
            if (-not $nr.IsEmpty -and $nr.Width -gt 2 -and $nr.Height -gt 2) {
                $inVp = ($nr.Right -gt $vpL -and $nr.Left -lt $vpR -and $nr.Bottom -gt $vpT -and $nr.Top -lt $vpB)
                if ($inVp -and $nr.Width -ge 10 -and $nr.Height -ge 10 -and $nr.Width -lt (($vpR - $vpL) * 0.95) -and $nr.Height -lt (($vpB - $vpT) * 0.95)) {
                    $midX = ($nr.Left + $nr.Right) / 2.0; $midY = ($nr.Top + $nr.Bottom) / 2.0
                    $aDist = [Math]::Sqrt([Math]::Pow($midX - $absX, 2) + [Math]::Pow($midY - $absY, 2))
                    if ($aDist -lt $bestAnchorDist) { $bestAnchorDist = $aDist; $anchorEl = $n }
                }
                $beyond = $false; $gap = [double]::MaxValue; $crossPenalty = 0.0
                if ($dir -eq 'down' -and $nr.Bottom -gt ($vpB + 2) -and $nr.Height -le ($vpB - $vpT)) {
                    $beyond = $true; $gap = [Math]::Abs($nr.Bottom - ($vpB + $dist))
                    $inCol = ($absX -ge ($nr.Left - 40) -and $absX -le ($nr.Right + 40))
                    $crossPenalty = if ($inCol) { 0.0 } else { [Math]::Abs((($nr.Left + $nr.Right) / 2.0) - $absX) * 2.5 + 300.0 }
                } elseif ($dir -eq 'up' -and $nr.Top -lt ($vpT - 2) -and $nr.Height -le ($vpB - $vpT)) {
                    $beyond = $true; $gap = [Math]::Abs($nr.Top - ($vpT - $dist))
                    $inCol = ($absX -ge ($nr.Left - 40) -and $absX -le ($nr.Right + 40))
                    $crossPenalty = if ($inCol) { 0.0 } else { [Math]::Abs((($nr.Left + $nr.Right) / 2.0) - $absX) * 2.5 + 300.0 }
                } elseif ($dir -eq 'right' -and $nr.Right -gt ($vpR + 2) -and $nr.Width -le ($vpR - $vpL)) {
                    $beyond = $true; $gap = [Math]::Abs($nr.Right - ($vpR + $dist))
                    $inRow = ($absY -ge ($nr.Top - 40) -and $absY -le ($nr.Bottom + 40))
                    $crossPenalty = if ($inRow) { 0.0 } else { [Math]::Abs((($nr.Top + $nr.Bottom) / 2.0) - $absY) * 2.5 + 300.0 }
                } elseif ($dir -eq 'left' -and $nr.Left -lt ($vpL - 2) -and $nr.Width -le ($vpR - $vpL)) {
                    $beyond = $true; $gap = [Math]::Abs($nr.Left - ($vpL - $dist))
                    $inRow = ($absY -ge ($nr.Top - 40) -and $absY -le ($nr.Bottom + 40))
                    $crossPenalty = if ($inRow) { 0.0 } else { [Math]::Abs((($nr.Top + $nr.Bottom) / 2.0) - $absY) * 2.5 + 300.0 }
                }
                $score = $gap + $crossPenalty
                if ($beyond -and $score -lt $bestScore) {
                    $sipCheck = $null
                    if ($n.TryGetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern, [ref]$sipCheck)) { $bestScore = $score; $bestSip = $sipCheck; $bestNode = $n }
                }
            }
            $ch = $script:Walker.GetFirstChild($n, $script:WalkCacheReq); $cc = 0
            while ($null -ne $ch -and $cc -lt 100 -and $rq.Count -lt 900) { $rq.Enqueue([pscustomobject]@{ el = $ch; cached = $true }); $ch = $script:Walker.GetNextSibling($ch, $script:WalkCacheReq); $cc++ }
        } catch {}
    }
    if ($null -ne $bestSip -and $null -ne $bestNode) {
        try {
            $tBefore = try { $bestNode.Current.BoundingRectangle } catch { $null }
            $aBefore = if ($null -ne $anchorEl) { try { $anchorEl.Current.BoundingRectangle } catch { $null } } else { $null }
            $bestSip.ScrollIntoView()
            Start-Sleep -Milliseconds 45
            $tAfter = try { $bestNode.Current.BoundingRectangle } catch { $null }
            $aAfter = if ($null -ne $anchorEl) { try { $anchorEl.Current.BoundingRectangle } catch { $null } } else { $null }
            if ((Test-RectMovedForScroll $tBefore $tAfter $vertical) -or (Test-RectMovedForScroll $aBefore $aAfter $vertical)) {
                return @{ ok = $true; tier = 'tier1_uia_reveal_scroll' }
            }
            return @{ ok = $false; tier = 'uia_scroll_noop_unmoved' }
        } catch {}
    }
    return @{ ok = $false; tier = 'uia_scroll_miss' }
}

function Invoke-ActOp($req) {
    $hwnd = [int64]$req.hwnd; $eid = [string]$req.eid; $rid = [string]$req.runtime_id
    $kind = ([string]$req.kind).ToLowerInvariant(); $actionName = [string]$req.action
    $value = if ($null -eq $req.value) { '' } else { [string]$req.value }
    $rx0 = [int]$req.root_x; $ry0 = [int]$req.root_y; $isTab = [bool]$req.is_tab
    $prefix = ([string]$hwnd) + ':'
    $key = $prefix + $eid; $target = $null
    if ($rid -and $script:RidCache.ContainsKey($prefix + $rid)) {
        $cand = $script:RidCache[$prefix + $rid]
        try { $null = $cand.Current.ControlType; $target = $cand } catch { $target = $null }
    }
    if ($null -eq $target -and $eid -and $script:Cache.ContainsKey($key)) {
        $cand = $script:Cache[$key]
        try {
            $null = $cand.Current.ControlType
            if ($rid) {
                $candRid = ''
                try {
                    $rawCR = $cand.GetRuntimeId()
                    if ($rawCR -is [System.Array]) { $candRid = ($rawCR -join '.') }
                } catch {}
                if (-not $candRid -or $candRid -eq $rid) { $target = $cand }
            } else {
                $target = $cand
            }
        } catch { $target = $null }
    }
    if ($null -eq $target -and $rid) {
        try {
            $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$hwnd)
            if ($null -ne $root) {
                $ridParts = ($rid -split '\.') | ForEach-Object { [int]$_ }
                $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::RuntimeIdProperty, [int[]]$ridParts)
                $target = $root.FindFirst([System.Windows.Automation.TreeScope]::Subtree, $cond)
            }
        } catch { $target = $null }
    }
    if ($null -eq $target) { return @{ ok = $false; tier = 'uia_miss' } }
    if ($kind -eq 'read_state') {
        $st = Read-ElemState $target '' $true $rx0 $ry0 $true $false
        return @{ ok = $true; tier = 'read_state'; selected = $st.selected; toggle_state = $st.toggle_state; value = $st.value; is_password = $st.is_password; focused = $st.focused; bounds = $st.bounds }
    }
    if ($actionName -eq 'AXScrollToVisible') {
        $sip = $null
        try {
            if ($target.TryGetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern, [ref]$sip)) { $sip.ScrollIntoView(); return @{ ok = $true; tier = 'tier1_uia_scroll'; bounds = (Get-RelBounds $target $rx0 $ry0) } }
        } catch {}
        return @{ ok = $false; tier = 'uia_no_pattern' }
    }
    if ($actionName -eq 'AXFocus') {
        try { $target.SetFocus(); return @{ ok = $true; tier = 'tier1_uia_focus'; bounds = (Get-RelBounds $target $rx0 $ry0) } } catch { return @{ ok = $false; tier = 'uia_focus_failed' } }
    }
    $sipPre = $null
    try { if ($target.TryGetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern, [ref]$sipPre)) { $sipPre.ScrollIntoView() } } catch {}
    if ($kind -eq 'set_value' -or $kind -eq 'type') {
        $vp = $null
        try {
            if ($target.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp)) {
                if (-not $vp.Current.IsReadOnly) {
                    $normExpected = $value.Replace("`r`n", "`n").Replace("`r", "`n")
                    $wroteDirect = $false
                    try { $vp.SetValue($value); $wroteDirect = $true } catch {}
                    $rb = ''; $isPwd = $false
                    try { $isPwd = [bool]$target.Current.IsPassword } catch {}
                    if ($wroteDirect -and (-not $isPwd)) {
                        for ($k = 0; $k -lt 4; $k++) {
                            try { $rb = [string]$vp.Current.Value } catch {}
                            $normRb = $rb.Replace("`r`n", "`n").Replace("`r", "`n")
                            if ($normRb -eq $normExpected) { break }
                            Start-Sleep -Milliseconds 18
                        }
                    }
                    # Only call SetFocus() + retry if background ValuePattern.SetValue did not take effect
                    $normRbFinal = $rb.Replace("`r`n", "`n").Replace("`r", "`n")
                    if ((-not $wroteDirect) -or ((-not $isPwd) -and ($normRbFinal -ne $normExpected))) {
                        try { $target.SetFocus(); $vp.SetValue($value); $wroteDirect = $true } catch {}
                        if ($wroteDirect -and (-not $isPwd)) {
                            for ($k = 0; $k -lt 4; $k++) {
                                try { $rb = [string]$vp.Current.Value } catch {}
                                $normRb = $rb.Replace("`r`n", "`n").Replace("`r", "`n")
                                if ($normRb -eq $normExpected) { break }
                                Start-Sleep -Milliseconds 20
                            }
                        }
                    }
                    if ($wroteDirect) {
                        return @{ ok = $true; tier = 'tier1_uia_value'; readback = $rb; is_password = $isPwd; bounds = (Get-RelBounds $target $rx0 $ry0) }
                    }
                }
            }
        } catch {}
        return @{ ok = $false; tier = 'uia_no_pattern'; bounds = (Get-RelBounds $target $rx0 $ry0) }
    }
    $ct = ''; try { $ct = $target.Current.ControlType.ProgrammaticName -replace '^ControlType\.', '' } catch {}
    $isToggleOrTab = $isTab -or ($ct -eq 'TabItem') -or ($ct -eq 'CheckBox') -or ($ct -eq 'RadioButton')
    $beforeSt = if ($isToggleOrTab) { Read-ElemState $target $ct $isTab $rx0 $ry0 $true $false } else { @{ has_selection = $false; selected = $false; toggle_state = ''; value = ''; bounds = (Get-RelBounds $target $rx0 $ry0) } }
    if ($kind -eq 'click' -and ($isTab -or $ct -eq 'TabItem' -or $ct -eq 'RadioButton') -and $beforeSt.has_selection -and $beforeSt.selected) {
        return @{ ok = $true; tier = 'already_selected'; selected = $true; changed = $false; bounds = $beforeSt.bounds }
    }
    $tier = 'uia_no_pattern'; $acted = $false
    $preferSelect = $isTab -or ($ct -eq 'TabItem') -or ($ct -eq 'RadioButton') -or ($ct -eq 'ListItem')
    if ($preferSelect) { try { $sp = $null; if ($target.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$sp)) { $sp.Select(); $acted = $true; $tier = 'tier1_uia_select' } } catch {} }
    if (-not $acted -and $ct -eq 'CheckBox') { try { $tp = $null; if ($target.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$tp)) { $tp.Toggle(); $acted = $true; $tier = 'tier1_uia_toggle' } } catch {} }
    if (-not $acted) { try { $ip = $null; if ($target.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$ip)) { $ip.Invoke(); $acted = $true; $tier = 'tier1_uia_invoke' } } catch {} }
    if (-not $acted) { try { $tp = $null; if ($target.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$tp)) { $tp.Toggle(); $acted = $true; $tier = 'tier1_uia_toggle' } } catch {} }
    if (-not $acted) { try { $sp = $null; if ($target.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$sp)) { $sp.Select(); $acted = $true; $tier = 'tier1_uia_select' } } catch {} }
    if (-not $acted) { try { $ep = $null; if ($target.TryGetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$ep)) { $ep.Expand(); $acted = $true; $tier = 'tier1_uia_expand' } } catch {} }
    if (-not $acted) { return @{ ok = $false; tier = 'uia_no_pattern'; bounds = $beforeSt.bounds } }
    $changed = $false; $afterSt = $beforeSt
    if ($isToggleOrTab -and $kind -eq 'click') {
        for ($k = 0; $k -lt 4; $k++) {
            $afterSt = Read-ElemState $target $ct $isTab $rx0 $ry0 $true $false
            if (($afterSt.selected -ne $beforeSt.selected) -or ($afterSt.toggle_state -ne $beforeSt.toggle_state) -or ($afterSt.value -ne $beforeSt.value)) { $changed = $true; break }
            Start-Sleep -Milliseconds 30
        }
    }
    return @{ ok = $true; tier = $tier; is_toggle_or_tab = $isToggleOrTab; changed = $changed; selected = $afterSt.selected; bounds = $afterSt.bounds }
}

while ($true) {
    $line = [Console]::In.ReadLine()
    if ($null -eq $line) { break }
    $line = $line.TrimStart([char]0xFEFF)
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    try {
        $req = $line | ConvertFrom-Json
        $op = [string]$req.op
        if ($op -eq 'quit') { break }
        elseif ($op -eq 'ping') { $res = @{ ok = $true } }
        elseif ($op -eq 'clear') {
            if ($null -eq $req.hwnd -or [string]$req.hwnd -eq '') { $script:Cache.Clear(); $script:RidCache.Clear(); $script:DocCache.Clear() }
            else { $pfx = ([string]$req.hwnd) + ':'; foreach ($k in @($script:Cache.Keys)) { if ($k.StartsWith($pfx)) { $script:Cache.Remove($k) } }; foreach ($k in @($script:RidCache.Keys)) { if ($k.StartsWith($pfx)) { $script:RidCache.Remove($k) } }; $script:DocCache.Remove($pfx) }
            $res = @{ ok = $true }
        }
        elseif ($op -eq 'extract') { $res = Invoke-Extract $req }
        elseif ($op -eq 'scroll') { $res = Invoke-ScrollOp $req }
        elseif ($op -eq 'search_offscreen') { $res = Invoke-SearchOffscreenOp $req }
        elseif ($op -eq 'scroll_to') { $res = Invoke-ScrollToOp $req }
        elseif ($op -eq 'act') { $res = Invoke-ActOp $req }
        else { $res = @{ ok = $false; error = 'unknown_op' } }
        [Console]::Out.WriteLine(($res | ConvertTo-Json -Compress -Depth 5))
    } catch {
        [Console]::Out.WriteLine((@{ ok = $false; error = [string]$_.Exception.Message } | ConvertTo-Json -Compress))
    }
}
