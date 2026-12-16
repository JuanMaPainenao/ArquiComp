# du.ps1 - Consola / debugger para la Debug Unit por UART
#
# Modo interactivo (sin argumentos): abre un prompt "du>"
#   .\scripts\du.ps1
#   .\scripts\du.ps1 -Port COM5          (sin -Port busca el puerto FTDI de la Basys 3)
#
# Modo un solo comando:
#   .\scripts\du.ps1 S
#   .\scripts\du.ps1 file programs\pipeline.hex
#
# Comandos:
#   (Enter)      un paso (igual que s)
#   s [N]        N pasos (un ciclo cada uno, default 1) y muestra la vista
#   r            correr hasta HALT y muestra la vista
#   rt [N]       reset y correr hasta HALT ciclo a ciclo guardando la historia
#   hist         diagrama de pipeline completo (instruccion x ciclo)
#   stats        estadisticas: ciclos, CPI, stalls, saltos y forwardings
#   d / v        muestra la vista sin ejecutar
#   x            reset del procesador
#   L w0 w1 ...  cargar instrucciones en hex desde la direccion 0
#   file X.hex   cargar un programa desde archivo (una palabra hex por linea)
#   mem [N]      listar las primeras N palabras de la memoria de programa
#   dmem         memoria de datos usada (palabras, bytes y valor con signo)
#   lat          contenido crudo de los latches intermedios
#   raw 4C 01..  mandar bytes crudos en hex y mostrar lo que vuelva
#   help / q
#
# La vista muestra:
#   - Pipeline horizontal: una caja por etapa (IF > ID > EX > MEM > WB) con la
#     instruccion y su dato principal, el color marca stall o flush, y abajo
#     flechas de forwarding desde MEM o WB hacia EX.
#   - Historia: diagrama instruccion x ciclo de los ultimos 12 ciclos, como en
#     los libros (stall = etapa*, X = descartada por salto). Se arma en la PC
#     con el dump de cada paso.
#   - Estadisticas al llegar a HALT (CPI, stalls, saltos, forwardings).
#   - Codigo alrededor del PC con la etapa en la que esta cada instruccion.
#   - Los 32 registros (en amarillo los que cambiaron en el ultimo comando).
#   - La memoria de datos usada (en amarillo las palabras que cambiaron).
#
# Formato del dump (ver src/top.v): 1 byte de estado (bit0 = halted) y despues
# palabras de 32 bits little-endian: PC, M, 20 latches, x0..x31, M palabras de
# memoria de datos.
param(
    [Parameter(Position=0, ValueFromRemainingArguments=$true)][string[]]$Args_,
    [string]$Port = ''
)

$CTX      = 4      # instrucciones antes y despues del PC en la vista
$IMEM_LEN = 256    # palabras de la memoria de programa (2^IMEM_ADDR_W)
$N_LAT    = 20     # latches en el dump (N_LAT en top.v)
$N_FIXED  = 2 + $N_LAT + 32                  # PC, M, latches, registros
$FIXED_LEN = 1 + 4 * $N_FIXED                # bytes antes de la memoria
$script:prev  = $null
$script:ciclo = 0
$script:last  = $null      # ultimo estado leido
$script:imem  = $null      # copia de la memoria de programa (se lee una vez)
$script:hist  = $null      # historia del pipeline (ver Add-Hist)

# Si no se pasa -Port se busca el puerto USB-serie FTDI (la Basys 3)
if ($Port -eq '') {
    $ftdi = Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue |
            Where-Object { $_.Manufacturer -eq 'FTDI' -and $_.Name -match '\((COM\d+)\)' } |
            Select-Object -First 1
    if ($ftdi) { $Port = [regex]::Match($ftdi.Name, 'COM\d+').Value } else { $Port = 'COM14' }
}

$p = New-Object System.IO.Ports.SerialPort $Port,38400,'None',8,'One'
$p.ReadTimeout = 3000
try { $p.Open() } catch { Write-Host "No pude abrir $Port : $_" -ForegroundColor Red; exit 1 }
$p.DiscardInBuffer()

# ------------------------------------------------------------------ UART
function Hex([byte[]]$b) { ($b | ForEach-Object { '{0:X2}' -f $_ }) -join ' ' }

function Recv([int]$n) {
    $buf = New-Object byte[] $n; $got = 0
    while ($got -lt $n) { $got += $p.Read($buf, $got, $n - $got) }
    ,$buf
}

function Send([byte[]]$tx) { $p.Write($tx, 0, $tx.Length) }

# Manda D/S/R y devuelve el estado completo
function Get-State([char]$cmd) {
    Send ([byte[]]@([byte]$cmd))
    $r = Recv $FIXED_LEN
    $w = New-Object 'uint32[]' $N_FIXED
    for ($i = 0; $i -lt $N_FIXED; $i++) { $w[$i] = [BitConverter]::ToUInt32($r, 1 + 4 * $i) }
    $m  = [int]$w[1]
    $rm = Recv (4 * $m)
    $mem = New-Object 'uint32[]' $m
    for ($i = 0; $i -lt $m; $i++) { $mem[$i] = [BitConverter]::ToUInt32($rm, 4 * $i) }
    $st = @{
        halted = ($r[0] -band 1)
        pc     = $w[0]
        lat    = $w[2..(1 + $N_LAT)]
        regs   = $w[(2 + $N_LAT)..($N_FIXED - 1)]
        dmem   = $mem
    }
    $script:last = $st
    $st
}

# Lee las primeras n palabras de la memoria de programa (comando 'P')
function Read-Imem([int]$n) {
    Send ([byte[]]@([byte][char]'P', [byte]($n -band 0xFF), [byte]($n -shr 8)))
    $r = Recv (4 * $n)
    $w = New-Object 'uint32[]' $n
    for ($i = 0; $i -lt $n; $i++) { $w[$i] = [BitConverter]::ToUInt32($r, 4 * $i) }
    ,$w
}

# La memoria de programa solo cambia con L, asi que se lee entera una vez y se guarda
function Get-Imem {
    if ($null -eq $script:imem) { $script:imem = Read-Imem $IMEM_LEN }
    ,$script:imem
}

# ------------------------------------------------------------------ Desensamblador RV32I
function Bits([uint32]$w, [int]$hi, [int]$lo) { ([int64]$w -shr $lo) -band ((1L -shl ($hi - $lo + 1)) - 1) }
function Sext([int64]$v, [int]$bits) { if ($v -band (1L -shl ($bits - 1))) { $v - (1L -shl $bits) } else { $v } }

function Disasm([uint32]$w, [int64]$addr) {
    if ($w -eq 0) { return 'HALT' }
    $op  = Bits $w 6 0
    $rd  = 'x' + (Bits $w 11 7)
    $f3  = Bits $w 14 12
    $rs1 = 'x' + (Bits $w 19 15)
    $rs2 = 'x' + (Bits $w 24 20)
    $f7  = Bits $w 31 25
    $immI = Sext (Bits $w 31 20) 12
    $immS = Sext (((Bits $w 31 25) -shl 5) -bor (Bits $w 11 7)) 12
    $immB = Sext (((Bits $w 31 31) -shl 12) -bor ((Bits $w 7 7) -shl 11) -bor ((Bits $w 30 25) -shl 5) -bor ((Bits $w 11 8) -shl 1)) 13
    $immJ = Sext (((Bits $w 31 31) -shl 20) -bor ((Bits $w 19 12) -shl 12) -bor ((Bits $w 20 20) -shl 11) -bor ((Bits $w 30 21) -shl 1)) 21
    $immU = Bits $w 31 12

    switch ($op) {
        0x33 {
            $n = switch ($f3) {
                0 { if ($f7 -eq 0x20) { 'sub' } else { 'add' } }
                1 { 'sll' } 2 { 'slt' } 3 { 'sltu' } 4 { 'xor' }
                5 { if ($f7 -eq 0x20) { 'sra' } else { 'srl' } }
                6 { 'or' } 7 { 'and' }
            }
            return "{0,-6}{1}, {2}, {3}" -f $n, $rd, $rs1, $rs2
        }
        0x13 {
            if ($w -eq 0x13) { return 'nop' }
            $sh = Bits $w 24 20
            switch ($f3) {
                1 { return "{0,-6}{1}, {2}, {3}" -f 'slli', $rd, $rs1, $sh }
                5 { $n = if ($f7 -eq 0x20) { 'srai' } else { 'srli' }; return "{0,-6}{1}, {2}, {3}" -f $n, $rd, $rs1, $sh }
            }
            $n = @{0='addi';2='slti';3='sltiu';4='xori';6='ori';7='andi'}[[int]$f3]
            return "{0,-6}{1}, {2}, {3}" -f $n, $rd, $rs1, $immI
        }
        0x03 {
            $n = @{0='lb';1='lh';2='lw';4='lbu';5='lhu'}[[int]$f3]
            if ($n) { return "{0,-6}{1}, {2}({3})" -f $n, $rd, $immI, $rs1 }
        }
        0x23 {
            $n = @{0='sb';1='sh';2='sw'}[[int]$f3]
            if ($n) { return "{0,-6}{1}, {2}({3})" -f $n, $rs2, $immS, $rs1 }
        }
        0x63 {
            $n = @{0='beq';1='bne';4='blt';5='bge';6='bltu';7='bgeu'}[[int]$f3]
            if ($n) { return "{0,-6}{1}, {2}, {3} ->0x{4:X3}" -f $n, $rs1, $rs2, $immB, ($addr + $immB) }
        }
        0x6F { return "{0,-6}{1}, {2} ->0x{3:X3}" -f 'jal', $rd, $immJ, ($addr + $immJ) }
        0x67 { return "{0,-6}{1}, {2}({3})" -f 'jalr', $rd, $immI, $rs1 }
        0x37 { return "{0,-6}{1}, 0x{2:X}" -f 'lui', $rd, $immU }
        0x17 { return "{0,-6}{1}, 0x{2:X}" -f 'auipc', $rd, $immU }
    }
    return '???'
}

# ------------------------------------------------------------------ Vista
$FWD  = @('ID', 'MEM', 'WB', '?')
$STG  = @('IF', 'ID', 'EX', 'MEM', 'WB')
$BOXW = 20                                  # ancho interior de cada caja del pipeline
# Caracteres de dibujo (se arman con [char] para que el .ps1 siga siendo ASCII)
$C_H  = [string][char]0x2500; $C_V  = [string][char]0x2502
$C_TL = [string][char]0x250C; $C_TR = [string][char]0x2510
$C_BL = [string][char]0x2514; $C_BR = [string][char]0x2518
$C_UP = [string][char]0x25B2; $C_CR = [string][char]0x253C

# Direccion de la instruccion que tiene un latch (pc4 = 0 -> burbuja)
function Stage-Addr([uint32]$pc4) { if ($pc4 -eq 0) { -1 } else { [int64]$pc4 - 4 } }

# Direccion de la instruccion en cada etapa: IF, ID, EX, MEM, WB (-1 = burbuja)
function Stage-Addrs($st) {
    $L = $st.lat
    @([int64]$st.pc, (Stage-Addr $L[2]), (Stage-Addr $L[3]), (Stage-Addr $L[8]), (Stage-Addr $L[11]))
}

function Imem-Word($imem, [int64]$a) {
    $i = [int]($a / 4)
    if ($a -ge 0 -and $i -lt $imem.Length) { $imem[$i] } else { [uint32]0 }
}

# HALT: opcode 0000000 o 1111111 (ver control_unit.v)
function Is-Halt([uint32]$w) { $op = $w -band 0x7F; ($op -eq 0) -or ($op -eq 0x7F) }

function Fmt-Hex([uint32]$v) { '0x{0:X8}' -f $v }
function To-Int32([uint32]$v) { [BitConverter]::ToInt32([BitConverter]::GetBytes($v), 0) }
# Valor corto: decimal si es chico, hex si no
function Fmt-Val([uint32]$v) { $i = To-Int32 $v; if ([Math]::Abs([int64]$i) -lt 100000) { "$i" } else { Fmt-Hex $v } }
# Ajusta un texto a w columnas (corta o rellena)
function Fit([string]$s, [int]$w) { if ($s.Length -gt $w) { $s.Substring(0, $w) } else { $s.PadRight($w) } }
# Desensamblado compacto para las cajas y la historia: "addi x1,x0,5"
function Short([string]$s) { ($s -replace '\s+', ' ') -replace ', ', ',' }

# Escribe una linea hecha de tramos @(texto, color)
function Write-Segs($segs) {
    foreach ($s in $segs) { Write-Host -NoNewline $s[0] -ForegroundColor $s[1] }
    Write-Host ''
}

# Pipeline horizontal: una caja por etapa, de izquierda a derecha, y abajo las
# flechas de forwarding desde MEM o WB hacia EX.
function Show-Pipeline($st, $imem) {
    $L  = $st.lat
    $hz = $L[15]
    $c10 = $L[10]; $c14 = $L[14]
    $stall = $hz -band 1; $redir = $hz -band 8; $fstop = $hz -band 16
    $addr = Stage-Addrs $st
    $word = @($L[0], $L[1], (Imem-Word $imem $addr[2]), (Imem-Word $imem $addr[3]), (Imem-Word $imem $addr[4]))

    $tag  = @('', '', '', '', '')
    $bcol = @('DarkCyan', 'DarkCyan', 'DarkCyan', 'DarkCyan', 'DarkCyan')
    $info = @('', '', '', '', '')
    if ($redir)      { foreach ($k in 0, 1) { $tag[$k] = 'flush'; $bcol[$k] = 'Red' } }
    elseif ($stall)  { foreach ($k in 0, 1) { $tag[$k] = 'stall'; $bcol[$k] = 'Yellow' }; $info[1] = 'espera el load' }
    elseif ($fstop)  { $tag[0] = 'frenado'; $bcol[0] = 'DarkGray'; $info[0] = 'HALT freno el fetch' }

    if ($addr[2] -ge 0) {
        if ($redir) { $info[2] = 'salta a 0x{0:X3}' -f $L[17] }
        else        { $info[2] = 'alu = ' + (Fmt-Val $L[16]) }
    }
    if ($addr[3] -ge 0) {
        if (Bits $c10 21 21)     { $info[3] = 'M[0x{0:X3}] <- {1}' -f $L[9], (Fmt-Val $L[19]) }
        elseif (Bits $c10 22 22) { $info[3] = 'lee M[0x{0:X3}]' -f $L[9] }
        else                     { $info[3] = 'alu = ' + (Fmt-Val $L[9]) }
    }
    if ($addr[4] -ge 0) {
        $rd = Bits $c14 31 27
        if ((Bits $c14 23 23) -and $rd -ne 0) { $info[4] = 'x{0} <- {1}' -f $rd, (Fmt-Val $L[18]) }
        elseif (Bits $c14 18 18)              { $info[4] = 'HALT llego a WB' }
        else                                  { $info[4] = 'no escribe' }
    }
    for ($k = 0; $k -lt 5; $k++) { if ($addr[$k] -lt 0) { $bcol[$k] = 'DarkGray' } }

    Write-Host "  ---- pipeline ---------------------------------------------------------------------------------------------" -ForegroundColor DarkCyan
    for ($line = 0; $line -lt 5; $line++) {
        $segs = @(, @('  ', 'Gray'))
        for ($k = 0; $k -lt 5; $k++) {
            $bub = $addr[$k] -lt 0
            switch ($line) {
                0 {
                    $hd = ' ' + $STG[$k] + $(if ($tag[$k]) { ' (' + $tag[$k] + ')' } else { '' }) + ' '
                    $segs += , @(($C_TL + $C_H + $hd + ($C_H * [Math]::Max(0, $BOXW - 1 - $hd.Length)) + $C_TR), $bcol[$k])
                }
                4 { $segs += , @(($C_BL + ($C_H * $BOXW) + $C_BR), $bcol[$k]) }
                default {
                    $segs += , @($C_V, $bcol[$k])
                    if ($bub) {
                        $txt = if ($line -eq 2) { '  (burbuja)' } else { '' }
                        $segs += , @((Fit $txt $BOXW), 'DarkGray')
                    } elseif ($line -eq 1) {
                        $segs += , @((Fit (' 0x{0:X3}' -f $addr[$k]) $BOXW), 'Gray')
                    } elseif ($line -eq 2) {
                        $segs += , @((Fit (' ' + (Short (Disasm $word[$k] $addr[$k]))) $BOXW), 'White')
                    } else {
                        $col = if ($tag[$k] -eq 'stall') { 'Yellow' } elseif ($tag[$k] -eq 'flush') { 'Red' } else { 'Gray' }
                        $segs += , @((Fit (' ' + $info[$k]) $BOXW), $col)
                    }
                    $segs += , @($C_V, $bcol[$k])
                }
            }
            if ($k -lt 4) { $segs += , @($(if ($line -eq 2) { '>' } else { ' ' }), 'DarkCyan') }
        }
        Write-Segs $segs
    }

    # Flechas de forwarding: salen de la caja de MEM (EX/MEM) o de WB (MEM/WB) y entran a EX
    $c7 = $L[7]
    $arrows = @()
    $center = { param($k) 2 + $k * ($BOXW + 3) + 1 + [int]($BOXW / 2) }
    $fa = Bits $hz 6 5; $fb = Bits $hz 8 7
    if ($fa -in 1, 2) {
        $v = if ($fa -eq 1) { $L[9] } else { $L[18] }
        $arrows += , @(((& $center 2) - 2), ((& $center (2 + $fa)) - 1), ('rs1 x{0} = {1} desde {2}' -f (Bits $c7 26 22), (Fmt-Val $v), $FWD[$fa]))
    }
    if ($fb -in 1, 2) {
        $v = if ($fb -eq 1) { $L[9] } else { $L[18] }
        $arrows += , @(((& $center 2) + 2), ((& $center (2 + $fb)) + 1), ('rs2 x{0} = {1} desde {2}' -f (Bits $c7 21 17), (Fmt-Val $v), $FWD[$fb]))
    }
    if ($arrows.Count -gt 0) {
        $width = 2 + 5 * ($BOXW + 3)
        $lblCol = ($arrows | ForEach-Object { $_[1] } | Measure-Object -Maximum).Maximum + 3
        $row = New-Object char[] $width
        for ($i = 0; $i -lt $width; $i++) { $row[$i] = ' ' }
        foreach ($a in $arrows) { $row[$a[0]] = $C_UP; $row[$a[1]] = $C_V }
        Write-Host ('  ' + (-join $row).Substring(2).TrimEnd()) -ForegroundColor Magenta
        for ($i = 0; $i -lt $arrows.Count; $i++) {
            for ($j = 0; $j -lt $width; $j++) { $row[$j] = ' ' }
            for ($j = $i + 1; $j -lt $arrows.Count; $j++) { $row[$arrows[$j][0]] = $C_V; $row[$arrows[$j][1]] = $C_V }
            $a = $arrows[$i]
            for ($j = $a[0] + 1; $j -lt $a[1]; $j++) { $row[$j] = if ($row[$j] -eq $C_V) { $C_CR } else { $C_H } }
            $row[$a[0]] = $C_BL; $row[$a[1]] = $C_BR
            $txt = (-join $row).Substring(0, $lblCol).TrimEnd()
            Write-Host ($txt.PadRight($lblCol) + $a[2]) -ForegroundColor Magenta
        }
    }

    $r = @()
    if ($hz -band 1)  { $r += 'STALL load-use (PC e IF/ID quietos, burbuja en ID/EX)' }
    if ($hz -band 8)  { $r += 'SALTO tomado (flush IF/ID e ID/EX)' }
    elseif ($hz -band 2) { $r += 'flush IF/ID' }
    if ($hz -band 16) { $r += 'HALT: fetch frenado' }
    if ($fa) { $r += 'fwd A desde ' + $FWD[$fa] }
    if ($fb) { $r += 'fwd B desde ' + $FWD[$fb] }
    if ($r.Count -eq 0) { $r = @('ninguno') }
    Write-Host ("  riesgos (proximo flanco): " + ($r -join ' | ')) -ForegroundColor Magenta

    $stages = @()
    for ($k = 0; $k -lt 5; $k++) { $stages += , @($STG[$k], $addr[$k]) }
    $stages
}

# ------------------------------------------------------------------ Historia
# Se arma en la PC con el dump de cada paso: cada instruccion que entra a IF es
# una fila, y en cada ciclo se anota en que etapa esta. Para saber a donde se
# movio cada una se usan los riesgos del ciclo anterior (stall, salto, HALT) y
# se confirma con las direcciones que manda el hardware.
#   celda: etapa normal | etapa* = stall | X = descartada por salto | -- = fetch frenado por HALT

function New-Inst([int64]$a) {
    $imem = Get-Imem
    $in = @{ id = $script:hist.inst.Count; addr = $a; word = (Imem-Word $imem $a); cells = @{}; flushed = $false }
    [void]$script:hist.inst.Add($in)
    $in
}

function Start-Hist($st) {
    $script:hist = @{ cycle = 0; snaps = New-Object System.Collections.ArrayList; inst = New-Object System.Collections.ArrayList
                      occ = (New-Object 'object[]' 5); haltCycle = -1 }
    $addr = Stage-Addrs $st
    for ($k = 0; $k -lt 5; $k++) {
        if ($addr[$k] -ge 0) { $in = New-Inst $addr[$k]; $in.cells[0] = $STG[$k]; $script:hist.occ[$k] = $in }
    }
    [void]$script:hist.snaps.Add(@{ hz = $st.lat[15] })
    if ($st.halted) { $script:hist.haltCycle = 0 }
}

function Add-Hist($st) {
    $h = $script:hist
    if ($null -eq $h) { return }
    $hz = $h.snaps[$h.snaps.Count - 1].hz          # riesgos del ciclo anterior
    $c  = [int]$h.cycle + 1
    $stall = $hz -band 1; $redir = $hz -band 8; $fstop = $hz -band 16
    $o = $h.occ
    $n = New-Object 'object[]' 5
    $stay = @{}
    $n[4] = $o[3]; $n[3] = $o[2]
    if ($redir) {
        foreach ($k in 0, 1) { if ($o[$k]) { $o[$k].cells[$c] = 'X'; $o[$k].flushed = $true } }
    } elseif ($stall) {
        $n[1] = $o[1]; $n[0] = $o[0]; $stay[0] = 1; $stay[1] = 1
    } else {
        $n[2] = $o[1]
        if ($fstop) { $n[0] = $o[0]; $stay[0] = 2 } else { $n[1] = $o[0] }
    }
    # Se confirma con lo que dice el hardware
    $addr = Stage-Addrs $st
    for ($k = 0; $k -lt 5; $k++) {
        if ($addr[$k] -lt 0) { $n[$k] = $null; continue }
        if ($null -eq $n[$k] -or $n[$k].addr -ne $addr[$k]) { $n[$k] = New-Inst $addr[$k]; $stay.Remove($k) }
        $code = $STG[$k]
        if ($stay[$k] -eq 1) { $code += '*' } elseif ($stay[$k] -eq 2) { $code = '--' }
        $n[$k].cells[$c] = $code
    }
    $h.occ = $n
    $h.cycle = $c
    [void]$h.snaps.Add(@{ hz = $st.lat[15] })
    if ($st.halted -and $h.haltCycle -lt 0) { $h.haltCycle = $c }
}

# Diagrama instruccion x ciclo. Sin -All muestra los ultimos $win ciclos; con -All
# toda la ejecucion en bloques de 16 ciclos.
function Show-History([int]$win = 12, [switch]$All) {
    Write-Host "  ---- historia (instruccion x ciclo) ----------------------------------------------------------------------" -ForegroundColor DarkCyan
    $h = $script:hist
    if ($null -eq $h) {
        Write-Host "  (sin historia: empieza con x o al cargar un programa; r corre en el hardware sin guardarla, usar rt)" -ForegroundColor DarkGray
        return
    }
    $cur = [int]$h.cycle
    if ($All) { $starts = @(for ($a = 0; $a -le $cur; $a += 16) { $a }) }
    else      { $starts = @([Math]::Max(0, $cur - $win + 1)) }
    foreach ($a in $starts) {
        $b = if ($All) { [Math]::Min($cur, $a + 15) } else { $cur }
        $hdr = '  ' + (Fit 'instruccion \ ciclo' 26)
        for ($c = $a; $c -le $b; $c++) { $hdr += '{0,4}' -f $c }
        Write-Host $hdr -ForegroundColor DarkCyan
        foreach ($in in $h.inst) {
            $any = $false
            for ($c = $a; $c -le $b; $c++) { if ($in.cells.ContainsKey($c)) { $any = $true; break } }
            if (-not $any) { continue }
            $lbl = Fit ('0x{0:X3} {1}' -f $in.addr, (Short (Disasm $in.word $in.addr))) 26
            Write-Host -NoNewline ('  ' + $lbl) -ForegroundColor $(if ($in.flushed) { 'DarkGray' } else { 'White' })
            for ($c = $a; $c -le $b; $c++) {
                if (-not $in.cells.ContainsKey($c)) { Write-Host -NoNewline '    '; continue }
                $code = $in.cells[$c]
                $col = 'Gray'
                if ($code -eq 'X') { $col = 'Red' } elseif ($code -eq '--') { $col = 'DarkGray' }
                elseif ($code.EndsWith('*')) { $col = 'Yellow' } elseif ($c -eq $cur) { $col = 'Cyan' }
                Write-Host -NoNewline (' ' + (Fit $code 3)) -ForegroundColor $col
            }
            Write-Host ''
        }
    }
    Write-Host "  etapa* = stall   X = descartada por salto   -- = fetch frenado por HALT" -ForegroundColor DarkGray
}

# Estadisticas de la ejecucion, calculadas con la historia (desde el reset hasta HALT)
function Show-Stats {
    Write-Host "  ---- estadisticas ------------------------------------------------------------------------------------------" -ForegroundColor DarkCyan
    $h = $script:hist
    if ($null -eq $h -or $h.haltCycle -lt 0) {
        Write-Host "  Hacen falta todos los ciclos desde el reset hasta HALT: usar rt, o x y despues s/Enter hasta HALT." -ForegroundColor DarkGray
        return
    }
    $cyc = [int]$h.haltCycle
    $done = @($h.inst | Where-Object { $_.cells.Values -contains 'WB' -and -not (Is-Halt $_.word) })
    $n = $done.Count
    $stalls = 0; $taken = 0; $fwdMem = 0; $fwdWb = 0
    for ($c = 0; $c -lt $cyc; $c++) {
        $hz = $h.snaps[$c].hz
        if ($hz -band 1) { $stalls++ }
        if ($hz -band 8) { $taken++ }
        foreach ($f in (Bits $hz 6 5), (Bits $hz 8 7)) { if ($f -eq 1) { $fwdMem++ } elseif ($f -eq 2) { $fwdWb++ } }
    }
    $flushed = @($h.inst | Where-Object { $_.flushed }).Count
    $cpi = if ($n -gt 0) { '{0:N2}' -f ($cyc / $n) } else { '-' }
    Write-Host ("  Ciclos hasta HALT           {0}" -f $cyc)
    Write-Host ("  Instrucciones completadas   {0} (sin contar el HALT)" -f $n)
    Write-Host ("  CPI                         {0}" -f $cpi)
    Write-Host ("  Stalls load-use             {0} (1 ciclo cada uno)" -f $stalls)
    Write-Host ("  Saltos tomados              {0} ({1} instrucciones descartadas)" -f $taken, $flushed)
    Write-Host ("  Forwardings                 {0} (desde MEM: {1}, desde WB: {2})" -f ($fwdMem + $fwdWb), $fwdMem, $fwdWb)
    if ($cyc -eq $n + 4 + $stalls + 2 * $taken) {
        Write-Host ("  Ciclos = {0} instrucciones + 4 de llenado + {1} stalls + 2 x {2} saltos" -f $n, $stalls, $taken) -ForegroundColor Gray
    }
}

function Show-Code($st, $imem, $stages) {
    $pcIdx = [int]($st.pc / 4)
    $first = [Math]::Max(0, $pcIdx - 4)
    $last  = [Math]::Min($IMEM_LEN - 1, $pcIdx + $CTX)
    Write-Host "  ---- codigo -----------------------------------------------------------------------------------------------" -ForegroundColor DarkCyan
    for ($i = $first; $i -le $last; $i++) {
        $a = 4 * $i
        $tags = @($stages | Where-Object { $_[1] -eq $a } | ForEach-Object { $_[0] })
        $tag = ($tags -join ',')
        $line = ("0x{0:X3}  {1:X8}  {2,-28} {3}" -f $a, $imem[$i], (Disasm $imem[$i] $a), $tag)
        if ($i -eq $pcIdx) {
            Write-Host -NoNewline "  "
            Write-Host ">> $line" -ForegroundColor Black -BackgroundColor Green
        } elseif ($tag) {
            Write-Host "     $line" -ForegroundColor White
        } else {
            Write-Host "     $line" -ForegroundColor DarkGray
        }
    }
}

function Show-Regs($st) {
    Write-Host "  ---- registros --------------------------------------------------------------------------------------------" -ForegroundColor DarkCyan
    for ($row = 0; $row -lt 8; $row++) {
        Write-Host -NoNewline "  "
        for ($col = 0; $col -lt 4; $col++) {
            $k = $row + 8 * $col
            $v = $st.regs[$k]
            $txt = "{0,-4}{1:X8} {2,11}   " -f "x$k", $v, (To-Int32 $v)
            $changed = $script:prev -and ($script:prev.regs[$k] -ne $v)
            if ($changed) { Write-Host -NoNewline $txt -ForegroundColor Yellow }
            elseif ($v -eq 0) { Write-Host -NoNewline $txt -ForegroundColor DarkGray }
            else { Write-Host -NoNewline $txt }
        }
        Write-Host ""
    }
}

function Show-Dmem($st, [switch]$Full) {
    $m = $st.dmem.Length
    Write-Host ("  ---- memoria de datos (usada: 0x000..0x{0:X3}, {1} palabras) ---------------------" -f (4 * $m - 1), $m) -ForegroundColor DarkCyan
    $max = if ($Full) { $m } else { [Math]::Min($m, 16) }
    for ($i = 0; $i -lt $max; $i++) {
        $v = $st.dmem[$i]
        $b = [BitConverter]::GetBytes($v)
        $txt = "  0x{0:X3}  {1:X8}   bytes {2}   {3,11}" -f (4 * $i), $v, (Hex $b), (To-Int32 $v)
        $changed = $script:prev -and (($i -ge $script:prev.dmem.Length) -or ($script:prev.dmem[$i] -ne $v))
        if ($changed) { Write-Host $txt -ForegroundColor Yellow }
        elseif ($v -eq 0) { Write-Host $txt -ForegroundColor DarkGray }
        else { Write-Host $txt }
    }
    if ($max -lt $m) { Write-Host "  ... ($($m - $max) palabras mas, usar 'dmem')" -ForegroundColor DarkGray }
}

function Show-View($st) {
    $imem = Get-Imem
    Write-Host ""
    $estado = if ($st.halted) { 'HALTED (pipeline vacio)' } else { 'corriendo' }
    $col    = if ($st.halted) { 'Red' } else { 'Cyan' }
    Write-Host ("  ciclo {0,-5} PC = 0x{1:X8}   " -f $script:ciclo, $st.pc) -NoNewline
    Write-Host $estado -ForegroundColor $col
    $stages = Show-Pipeline $st $imem
    Show-History
    Show-Code $st $imem $stages
    Show-Regs $st
    Show-Dmem $st
    $script:prev = $st
}

function Show-Latches($st) {
    $names = @('IF  instr', 'IF/ID instr', 'IF/ID pc4', 'ID/EX pc4', 'ID/EX rs1_data', 'ID/EX rs2_data',
               'ID/EX imm', 'ID/EX ctrl', 'EX/MEM pc4', 'EX/MEM alu_result', 'EX/MEM ctrl',
               'MEM/WB pc4', 'MEM/WB alu_result', 'MEM/WB load_data', 'MEM/WB ctrl', 'riesgos',
               'EX alu (comb.)', 'EX destino salto', 'WB dato a rd', 'EX/MEM store_data')
    for ($i = 0; $i -lt $N_LAT; $i++) { Write-Host ("  {0,2}  {1,-18} {2}" -f $i, $names[$i], (Fmt-Hex $st.lat[$i])) }
    $c = $st.lat[7]
    Write-Host ("  ID/EX ctrl: rd=x{0} rs1=x{1} rs2=x{2} f3={3} f7b5={4} reg_write={5} alu_src={6} alu_op={7} mem_read={8} mem_write={9} wb_sel={10} branch={11} jump={12} jalr={13} halt={14}" -f `
        (Bits $c 31 27), (Bits $c 26 22), (Bits $c 21 17), (Bits $c 16 14), (Bits $c 13 13), (Bits $c 12 12), (Bits $c 11 11),
        (Bits $c 10 9), (Bits $c 8 8), (Bits $c 7 7), (Bits $c 6 5), (Bits $c 4 4), (Bits $c 3 3), (Bits $c 2 2), (Bits $c 1 1))
    foreach ($k in 10, 14) {
        $c = $st.lat[$k]
        Write-Host ("  {0} ctrl: rd=x{1} f3={2} reg_write={3} mem_read={4} mem_write={5} wb_sel={6} halt={7}" -f `
            $(if ($k -eq 10) { 'EX/MEM' } else { 'MEM/WB' }), (Bits $c 31 27), (Bits $c 26 24), (Bits $c 23 23),
            (Bits $c 22 22), (Bits $c 21 21), (Bits $c 20 19), (Bits $c 18 18))
    }
}

# ------------------------------------------------------------------ Comandos
# Reset del procesador (comando X) y arranque de la historia
function Reset-Cpu {
    Send ([byte[]]@([byte][char]'X'))
    $r = Recv 1
    if ($r[0] -eq 0x4B) { Write-Host "OK, reset" -ForegroundColor Green }
    else { Write-Host ("Respuesta inesperada: {0:X2}" -f $r[0]) -ForegroundColor Red }
    $script:ciclo = 0; $script:prev = $null
    Start-Hist (Get-State 'D')
}

function Run-Cmd([string[]]$tok) {
    $c = $tok[0].ToUpper()
    $rest = @($tok | Select-Object -Skip 1)

    switch ($c) {
        'RAW' {
            $tx = [byte[]]($rest | ForEach-Object { [Convert]::ToByte($_, 16) })
            Send $tx
            Write-Host ("TX: " + (Hex $tx))
            Start-Sleep -Milliseconds 300
            $n = $p.BytesToRead
            if ($n -gt 0) { Write-Host ("RX: " + (Hex (Recv $n))) } else { Write-Host "RX: (nada)" }
            return
        }
        'MEM' {
            $n = 16
            if ($rest.Count -ge 1) { $n = [int]$rest[0] }
            if ($n -lt 1 -or $n -gt $IMEM_LEN) { Write-Host "Uso: mem [N]   (1..$IMEM_LEN, default 16)"; return }
            $mem = Read-Imem $n
            for ($i = 0; $i -lt $n; $i++) {
                Write-Host ("  0x{0:X3}  {1:X8}  {2}" -f (4 * $i), $mem[$i], (Disasm $mem[$i] (4 * $i)))
            }
            return
        }
        'DMEM' {
            $st = Get-State 'D'
            Show-Dmem $st -Full
            $script:prev = $st
            return
        }
        'LAT' {
            Show-Latches (Get-State 'D')
            return
        }
        'FILE' {
            if ($rest.Count -ne 1) { Write-Host "Uso: file programa.hex"; return }
            # La ruta se busca desde la carpeta actual y, si no esta, desde TP_Final/
            if (-not (Test-Path $rest[0])) {
                $alt = Join-Path (Split-Path $PSScriptRoot -Parent) $rest[0]
                if (Test-Path $alt) { $rest[0] = $alt }
                else { Write-Host "No existe $($rest[0]) (busque en $(Get-Location) y en $(Split-Path $PSScriptRoot -Parent))" -ForegroundColor Red; return }
            }
            $words = @(); $n = 0
            foreach ($line in Get-Content $rest[0]) {
                $n++
                $l = ($line -replace '(#|//|;).*$', '').Trim() -replace '^0x', ''
                if ($l -eq '') { continue }
                if ($l -notmatch '^[0-9a-fA-F]{1,8}$') { Write-Host "Linea ${n}: '$line' no es una palabra hex" -ForegroundColor Red; return }
                $words += $l
            }
            if ($words.Count -eq 0) { Write-Host "El archivo no tiene instrucciones"; return }
            if ([Convert]::ToUInt32($words[-1], 16) -ne 0) { $words += '00000000'; Write-Host "(agrego HALT al final)" }
            if ($words.Count -gt $IMEM_LEN) { Write-Host "El programa tiene $($words.Count) instrucciones y la memoria tiene $IMEM_LEN" -ForegroundColor Red; return }
            Write-Host "Cargando $($words.Count) instrucciones de $($rest[0])..."
            Run-Cmd (@('L') + $words)
            return
        }
        'L' {
            if ($rest.Count -eq 0) { Write-Host "Uso: L 00500093 00a00113 ..."; return }
            $tx = @([byte][char]'L', [byte]($rest.Count -band 0xFF), [byte]($rest.Count -shr 8))
            foreach ($w in $rest) { $tx += [BitConverter]::GetBytes([Convert]::ToUInt32($w, 16)) }
            Send ([byte[]]$tx)
            $r = Recv 1
            if ($r[0] -eq 0x4B) { Write-Host "OK, cargado ($($rest.Count) instrucciones)" -ForegroundColor Green }
            else { Write-Host ("Respuesta inesperada: {0:X2}" -f $r[0]) -ForegroundColor Red }
            $script:imem = $null                 # el programa cambio
            $script:ciclo = 0; $script:prev = $null
            $st = Get-State 'D'
            Start-Hist $st
            Show-View $st
            return
        }
        'X' {
            Reset-Cpu
            Show-View $script:last
            return
        }
        'S' {
            $n = 1
            if ($rest.Count -ge 1) { $n = [int]$rest[0] }
            $startHalted = $script:last -and $script:last.halted
            $st = $null
            for ($k = 0; $k -lt $n; $k++) {
                # cpu_en se corta con halted: si ya estaba halted, el paso no ejecuta
                $wasHalted = $script:last -and $script:last.halted
                $st = Get-State 'S'
                if (-not $wasHalted) {
                    if ($script:ciclo -is [int]) { $script:ciclo++ }
                    Add-Hist $st
                }
                if ($st.halted) { break }
            }
            Show-View $st
            if ($st.halted -and -not $startHalted) { Show-Stats }
            return
        }
        'R' {
            try { $st = Get-State 'R' }
            catch {
                Write-Host "No llego a HALT en 3 s (programa sin HALT o loop infinito)." -ForegroundColor Red
                Write-Host "La Debug Unit sigue en modo continuo: apreta BTNC (reset) en la placa." -ForegroundColor Red
                return
            }
            # El hardware corrio solo: no hay historia de los ciclos intermedios
            $script:ciclo = '?'; $script:hist = $null
            Show-View $st
            return
        }
        'RT' {
            # Como r, pero ciclo a ciclo desde el reset, guardando la historia
            $max = 5000
            if ($rest.Count -ge 1) { $max = [int]$rest[0] }
            Reset-Cpu
            $st = $script:last
            while (-not $st.halted -and $script:ciclo -lt $max) {
                $st = Get-State 'S'
                $script:ciclo++
                Add-Hist $st
                if ($script:ciclo % 10 -eq 0) { Write-Host -NoNewline ("`r  corriendo... ciclo {0}" -f $script:ciclo) }
            }
            Write-Host -NoNewline "`r                              `r"
            Show-View $st
            if ($st.halted) { Show-Stats }
            else { Write-Host "  No llego a HALT en $max ciclos (loop infinito?). Seguir con s o rt N." -ForegroundColor Red }
            return
        }
        'HIST' {
            Show-History -All
            return
        }
        'STATS' {
            Show-Stats
            return
        }
        { 'D','V' -contains $_ } {
            Show-View (Get-State 'D')
            return
        }
        default { Write-Host "Comando desconocido: $c (escribi help)" -ForegroundColor Yellow }
    }
}

$help = @"
Comandos:
  (Enter)       un paso (un ciclo de clock)
  s [N]         N pasos
  r             correr hasta HALT (en el hardware, sin historia)
  rt [N]        reset y correr hasta HALT ciclo a ciclo, guardando la historia (max N ciclos)
  hist          diagrama instruccion x ciclo completo
  stats         estadisticas de la ejecucion (CPI, stalls, saltos, forwardings)
  d / v         ver estado sin ejecutar
  x             reset del procesador
  L w0 w1 ...   cargar instrucciones (hex)
  file X.hex    cargar programa desde archivo (ej: file programs\pipeline.hex)
  mem [N]       listar memoria de programa (default 16 palabras)
  dmem          memoria de datos usada completa
  lat           latches intermedios en crudo
  raw 44 ...    mandar bytes crudos (hex)
  q             salir
"@

try {
    if ($Args_.Count -gt 0) {
        Run-Cmd $Args_
    } else {
        Write-Host "Debug Unit en $Port @ 38400. Enter = un paso, help = comandos, q = salir."
        $st = Get-State 'D'
        # Si el procesador esta recien reseteado se empieza a guardar la historia
        $L = $st.lat
        if ($st.pc -eq 0 -and $L[2] -eq 0 -and $L[3] -eq 0 -and $L[8] -eq 0 -and $L[11] -eq 0) { Start-Hist $st }
        Show-View $st
        while ($true) {
            Write-Host -NoNewline "du> "
            $line = [Console]::ReadLine()
            if ($null -eq $line) { break }
            $tok = @($line.Trim() -split '\s+' | Where-Object { $_ -ne '' })
            if ($tok.Count -eq 0) { $tok = @('S') }      # Enter solo = un paso
            if ('q','quit','exit' -contains $tok[0].ToLower()) { break }
            if ($tok[0].ToLower() -eq 'help') { Write-Host $help; continue }
            try { Run-Cmd $tok } catch { Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red; $p.DiscardInBuffer() }
        }
    }
}
finally { $p.Close() }
