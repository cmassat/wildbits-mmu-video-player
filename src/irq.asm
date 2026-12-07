.autsiz

; ------------------------------------------------------------
; F256K2 / Core2x interrupt setup for 65C816 native mode.
;
; In native mode the CPU fetches IRQ from $00FFEE, not $00FFFE.
; Flash only populates the emulation vectors ($FFFA/$FFFC/$FFFE),
; so a `cli` in native mode jumps into whatever bytes happen to sit
; at $FFEE and the machine locks. Two things have to happen first:
; $E000-$FFFF must be RAM, and the native vectors must be written.
;
; Call order from start:
;   ... sei / xce / txs / tcd / phk,plb ...
;   jsr irq.init_mem     ; slot 7 -> RAM  (before MOVE_IO/MOVE_FLASH:
;                        ;  the copy reads flash at its normal mapping)
;   ... SRAM_EN, MOVE_IO, MOVE_FLASH ...
;   jsr irq.install      ; needs the interrupt controller at $F0:1660
;   cli
; ------------------------------------------------------------

irq .namespace

; ---- MMU ----------------------------------------------------
MMU_EDIT_SLOT_HI = $000003
MMU_EDIT_SLOT7   = $00000F
SLOT7_BLOCK      = $07          ; flat SRAM $00:E000-$00:FFFF

; 8 KB scratch for the flash image while slot 7 is being swapped.
; Extended SRAM, reached by long addressing, so it costs nothing in
; bank 0 and cannot collide with the code, the variables, the stack
; or any loader buffer however that layout moves. init_mem sets
; SRAM_EN itself before the copy.
SLOT7_SHADOW     = $010000

; ---- Interrupt controller -----------------------------------
; Page-0 I/O with MOVE_IO set: $Dxxx appears at $F01xxx.
INT_PENDING0 = $f01660
INT_PENDING1 = $f01661
INT_PENDING2 = $f01662
INT_PENDING3 = $f01663
INT_MASK0    = $f0166C
INT_MASK1    = $f0166D
INT_MASK2    = $f0166E
INT_MASK3    = $f0166F
SOF_BIT      = $01              ; group 0, bit 0 = start of frame

; ---- Native vectors (valid only once slot 7 is RAM) ---------
VEC_COP   = $00FFE4
VEC_BRK   = $00FFE6
VEC_ABORT = $00FFE8
VEC_NMI   = $00FFEA
VEC_IRQ   = $00FFEE

.section code

; ------------------------------------------------------------
; Start-of-frame handler.
;
; Native-mode IRQ does not change the M/X widths, so A/X/Y are
; pushed at the interrupted code's widths. PLP restores those
; widths before the pulls, which is what keeps the byte counts
; matched. DBR and DP are saved too: sof_counter and semaphore
; are absolute addresses and would otherwise land in whatever
; bank the interrupted code was using.
; ------------------------------------------------------------
sof_irq
    pha
    phx
    phy
    php
    phb
    phd

    #all16
    lda #0
    tcd                     ; DP = 0
    #all8
    phk
    plb                     ; DBR = program bank

    lda INT_PENDING0
    and #SOF_BIT
    beq _not_sof
    lda #SOF_BIT
    sta INT_PENDING0        ; write 1 to clear
    inc sof_counter
    inc semaphore
    jsr terminal.on_vblank  ; move the text base, if a scroll asked for it
_not_sof
    pld
    plb
    plp                     ; back to the entry widths
    ply
    plx
    pla
    rti

; Anything that is not the IRQ. Without these the native COP/BRK/
; ABORT/NMI vectors hold flash garbage and a stray `brk` gives the
; same silent freeze as an unset IRQ vector.
stray
    rti

; ------------------------------------------------------------
; Put RAM under $E000-$FFFF so the vectors can be patched.
; Copies the flash image out, points slot 7 at SRAM block $07
; (which is flat $00:E000-$00:FFFF, so the addresses do not move),
; then copies the image back.
;
; On Core2x the slot edit itself does nothing: with $0000 bit 3 set
; (SRAM_EN below), bank 0 bypasses the slot table and $E000 is already
; SRAM block $07 (measured 2026-12-06, tests/e2e/sd_window). What makes
; the vectors writable is that 24-bit decode, not the remap. Kept because
; it is harmless and correct on a core that does use the table.
; ------------------------------------------------------------
init_mem
    sei
    #all8
    ; SRAM_EN: makes flat SRAM reachable by long addressing. Safe to set
    ; this early -- it moves neither the I/O window nor the flash mapping,
    ; so $E000 below still reads flash.
    lda MMU_MEM_CTRL
    ora #$08
    sta MMU_MEM_CTRL

    #acc8idx16
    ldx #$0000
_copy
    lda $e000,x             ; abs,x  -- flash
    sta SLOT7_SHADOW,x      ; long,x -- extended SRAM
    inx
    cpx #$2000
    bne _copy

    lda MMU_MEM_CTRL
    ora #%10000000          ; EDIT_EN = 1
    sta MMU_MEM_CTRL

    lda MMU_EDIT_SLOT_HI
    and #%00111111          ; slot 7 block high bits = 0
    sta MMU_EDIT_SLOT_HI

    lda #SLOT7_BLOCK
    sta MMU_EDIT_SLOT7

    ldx #$0000
_restore
    lda SLOT7_SHADOW,x      ; long,x
    sta $e000,x             ; now RAM-backed
    inx
    cpx #$2000
    bne _restore

    lda MMU_MEM_CTRL
    and #%01111111          ; EDIT_EN = 0
    sta MMU_MEM_CTRL
    #all8
    rts

; ------------------------------------------------------------
; Route SOF to sof_irq and everything else to nothing.
; Caller does the cli.
; ------------------------------------------------------------
install
    #all8

    ; Mask every group before touching vectors. An unmasked source
    ; in a group the handler does not acknowledge re-asserts forever.
    lda #$ff
    sta INT_MASK0
    sta INT_MASK1
    sta INT_MASK2
    sta INT_MASK3

    ; Clear anything already pending from before we took over.
    sta INT_PENDING0
    sta INT_PENDING1
    sta INT_PENDING2
    sta INT_PENDING3

    lda #<sof_irq
    sta VEC_IRQ
    lda #>sof_irq
    sta VEC_IRQ + 1

    lda #<stray
    sta VEC_COP
    sta VEC_BRK
    sta VEC_ABORT
    sta VEC_NMI
    lda #>stray
    sta VEC_COP + 1
    sta VEC_BRK + 1
    sta VEC_ABORT + 1
    sta VEC_NMI + 1

    stz sof_counter

    lda #$ff ^ SOF_BIT      ; enable SOF only
    sta INT_MASK0
    rts

.endsection

.section variables
sof_counter
    .byte 0
semaphore
    .byte 0
.endsection

.endnamespace
