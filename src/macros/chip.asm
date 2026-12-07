; ============================================================
; 65C816 Register Size Control:
;   SEP #$20  -> Set bit 5 of P  -> A = 8-bit
;   SEP #$10  -> Set bit 4 of P  -> X/Y = 8-bit
;   REP #$20  -> Clear bit 5 of P -> A = 16-bit
;   REP #$10  -> Clear bit 4 of P -> X/Y = 16-bit
;   SEP #$30  -> Both A and X/Y = 8-bit  (M and X bits set)
;   REP #$30  -> Both A and X/Y = 16-bit (M and X bits cleared)
; ============================================================

all16    .macro
    .al
    .xl
    rep #$30
.endmacro

all8 .macro
    .as
    .xs
    sep #$30
.endmacro

acc16idx8 .macro
    .al
    .xs
    rep #$20   ; clear M bit -> A = 16-bit
    sep #$10   ; set X bit   -> X,Y = 8-bit
.endmacro

acc8idx16 .macro
    .as
    .xl
    sep #$20
    rep #$10
.endmacro

push_reg .macro
    ; 1. Preserve original state immediately
    ; Note: Pushes 1 or 2 bytes based on the state the CPU ENTERED with.
    PHA
    PHX
    PHY
    PHP ; Save flags (so we can restore them at the end)
.endmacro

pull_reg .macro
    ; 3. Restore exactly what we saved
    PLP         ; Restore flags to what they were on ENTRY
    ; Note: CPU is now back in original 8/16-bit mode for the pulls
    PLY
    PLX
    PLA
.endmacro
