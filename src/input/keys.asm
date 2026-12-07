; ------------------------------------------------------------------
; Logical key codes, shared by every input device.
;
; The point of these is that a caller never learns which device produced an
; event. The keyboard module maps both WASD and the arrow keys onto them; the
; joystick module maps the stick and its buttons onto the same set. A browser
; or menu handles six codes and stays device-agnostic.
;
; Include this before any module in src/input/.
; ------------------------------------------------------------------

; ASCII where one exists, so a text field could consume these unchanged.
KEY_BACKSPACE = $08
KEY_RETURN    = $0d

; The arrows and the stick have no ASCII code, so they sit above $7f where they
; cannot collide with a character some other key actually produces.
KEY_UP        = $80
KEY_DOWN      = $81
KEY_LEFT      = $82
KEY_RIGHT     = $83
