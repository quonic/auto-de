// Core X11 types and protocol constants: ids, masks, predefined atoms, error codes.
package x11

Window   :: u32
Atom     :: u32
Drawable :: u32
Gcontext :: u32
Colormap :: u32
Visual_Id :: u32
Timestamp :: u32

NONE          :: u32(0)
CURRENT_TIME  :: Timestamp(0)
ANY_PROPERTY_TYPE :: Atom(0)
POINTER_ROOT  :: Window(1)
COPY_FROM_PARENT :: u32(0)

// Window classes (CreateWindow).
WINDOW_CLASS_COPY_FROM_PARENT :: u16(0)
WINDOW_CLASS_INPUT_OUTPUT     :: u16(1)
WINDOW_CLASS_INPUT_ONLY       :: u16(2)

// Event masks.
EVENT_MASK_KEY_PRESS             :: u32(1 << 0)
EVENT_MASK_KEY_RELEASE           :: u32(1 << 1)
EVENT_MASK_BUTTON_PRESS          :: u32(1 << 2)
EVENT_MASK_BUTTON_RELEASE        :: u32(1 << 3)
EVENT_MASK_ENTER_WINDOW          :: u32(1 << 4)
EVENT_MASK_LEAVE_WINDOW          :: u32(1 << 5)
EVENT_MASK_POINTER_MOTION        :: u32(1 << 6)
EVENT_MASK_POINTER_MOTION_HINT   :: u32(1 << 7)
EVENT_MASK_BUTTON_MOTION         :: u32(1 << 13)
EVENT_MASK_KEYMAP_STATE          :: u32(1 << 14)
EVENT_MASK_EXPOSURE              :: u32(1 << 15)
EVENT_MASK_VISIBILITY_CHANGE     :: u32(1 << 16)
EVENT_MASK_STRUCTURE_NOTIFY      :: u32(1 << 17)
EVENT_MASK_RESIZE_REDIRECT       :: u32(1 << 18)
EVENT_MASK_SUBSTRUCTURE_NOTIFY   :: u32(1 << 19)
EVENT_MASK_SUBSTRUCTURE_REDIRECT :: u32(1 << 20)
EVENT_MASK_FOCUS_CHANGE          :: u32(1 << 21)
EVENT_MASK_PROPERTY_CHANGE       :: u32(1 << 22)
EVENT_MASK_COLORMAP_CHANGE       :: u32(1 << 23)
EVENT_MASK_OWNER_GRAB_BUTTON     :: u32(1 << 24)

// Window attribute value-mask bits (CreateWindow, ChangeWindowAttributes).
CW_BACK_PIXMAP       :: u32(1 << 0)
CW_BACK_PIXEL        :: u32(1 << 1)
CW_BORDER_PIXMAP     :: u32(1 << 2)
CW_BORDER_PIXEL      :: u32(1 << 3)
CW_BIT_GRAVITY       :: u32(1 << 4)
CW_WIN_GRAVITY       :: u32(1 << 5)
CW_BACKING_STORE     :: u32(1 << 6)
CW_BACKING_PLANES    :: u32(1 << 7)
CW_BACKING_PIXEL     :: u32(1 << 8)
CW_OVERRIDE_REDIRECT :: u32(1 << 9)
CW_SAVE_UNDER        :: u32(1 << 10)
CW_EVENT_MASK        :: u32(1 << 11)
CW_DONT_PROPAGATE    :: u32(1 << 12)
CW_COLORMAP          :: u32(1 << 13)
CW_CURSOR            :: u32(1 << 14)

// ConfigureWindow value-mask bits (also ConfigureRequest.value_mask).
CONFIG_X            :: u32(1 << 0)
CONFIG_Y            :: u32(1 << 1)
CONFIG_WIDTH        :: u32(1 << 2)
CONFIG_HEIGHT       :: u32(1 << 3)
CONFIG_BORDER_WIDTH :: u32(1 << 4)
CONFIG_SIBLING      :: u32(1 << 5)
CONFIG_STACK_MODE   :: u32(1 << 6)

// Stack modes.
STACK_ABOVE     :: u32(0)
STACK_BELOW     :: u32(1)
STACK_TOP_IF    :: u32(2)
STACK_BOTTOM_IF :: u32(3)
STACK_OPPOSITE  :: u32(4)

// GC value-mask bits (CreateGC).
GC_FUNCTION           :: u32(1 << 0)
GC_PLANE_MASK         :: u32(1 << 1)
GC_FOREGROUND         :: u32(1 << 2)
GC_BACKGROUND         :: u32(1 << 3)
GC_LINE_WIDTH         :: u32(1 << 4)
GC_GRAPHICS_EXPOSURES :: u32(1 << 16)

// ChangeProperty modes.
PROP_MODE_REPLACE :: u8(0)
PROP_MODE_PREPEND :: u8(1)
PROP_MODE_APPEND  :: u8(2)

// PropertyNotify states.
PROPERTY_NEW_VALUE :: u8(0)
PROPERTY_DELETE    :: u8(1)

// SetInputFocus revert-to.
REVERT_TO_NONE         :: u8(0)
REVERT_TO_POINTER_ROOT :: u8(1)
REVERT_TO_PARENT       :: u8(2)

// Map states (GetWindowAttributes).
MAP_STATE_UNMAPPED   :: u8(0)
MAP_STATE_UNVIEWABLE :: u8(1)
MAP_STATE_VIEWABLE   :: u8(2)

// Image formats (PutImage).
IMAGE_FORMAT_XY_BITMAP :: u8(0)
IMAGE_FORMAT_XY_PIXMAP :: u8(1)
IMAGE_FORMAT_Z_PIXMAP  :: u8(2)

// Core event codes (without the 0x80 "sent" bit).
KEY_PRESS         :: u8(2)
KEY_RELEASE       :: u8(3)
BUTTON_PRESS      :: u8(4)
BUTTON_RELEASE    :: u8(5)
MOTION_NOTIFY     :: u8(6)
ENTER_NOTIFY      :: u8(7)
LEAVE_NOTIFY      :: u8(8)
FOCUS_IN          :: u8(9)
FOCUS_OUT         :: u8(10)
KEYMAP_NOTIFY     :: u8(11)
EXPOSE            :: u8(12)
CREATE_NOTIFY     :: u8(16)
DESTROY_NOTIFY    :: u8(17)
UNMAP_NOTIFY      :: u8(18)
MAP_NOTIFY        :: u8(19)
MAP_REQUEST       :: u8(20)
REPARENT_NOTIFY   :: u8(21)
CONFIGURE_NOTIFY  :: u8(22)
CONFIGURE_REQUEST :: u8(23)
PROPERTY_NOTIFY   :: u8(28)
SELECTION_CLEAR   :: u8(29)
SELECTION_REQUEST :: u8(30)
SELECTION_NOTIFY  :: u8(31)
CLIENT_MESSAGE    :: u8(33)
GENERIC_EVENT     :: u8(35)

SENT_EVENT_BIT :: u8(0x80)

// Error codes.
ERROR_REQUEST        :: u8(1)
ERROR_VALUE          :: u8(2)
ERROR_WINDOW         :: u8(3)
ERROR_PIXMAP         :: u8(4)
ERROR_ATOM           :: u8(5)
ERROR_CURSOR         :: u8(6)
ERROR_FONT           :: u8(7)
ERROR_MATCH          :: u8(8)
ERROR_DRAWABLE       :: u8(9)
ERROR_ACCESS         :: u8(10)
ERROR_ALLOC          :: u8(11)
ERROR_COLORMAP       :: u8(12)
ERROR_GCONTEXT       :: u8(13)
ERROR_ID_CHOICE      :: u8(14)
ERROR_NAME           :: u8(15)
ERROR_LENGTH         :: u8(16)
ERROR_IMPLEMENTATION :: u8(17)

// Not an X error: the request got neither a reply nor an error (the server
// skipped it), or the connection setup failed.
ERROR_NO_REPLY :: u8(0)

// Core request opcodes.
OP_CREATE_WINDOW            :: u8(1)
OP_CHANGE_WINDOW_ATTRIBUTES :: u8(2)
OP_GET_WINDOW_ATTRIBUTES    :: u8(3)
OP_DESTROY_WINDOW           :: u8(4)
OP_REPARENT_WINDOW          :: u8(7)
OP_MAP_WINDOW               :: u8(8)
OP_UNMAP_WINDOW             :: u8(10)
OP_CONFIGURE_WINDOW         :: u8(12)
OP_GET_GEOMETRY             :: u8(14)
OP_INTERN_ATOM              :: u8(16)
OP_GET_ATOM_NAME            :: u8(17)
OP_CHANGE_PROPERTY          :: u8(18)
OP_DELETE_PROPERTY          :: u8(19)
OP_GET_PROPERTY             :: u8(20)
OP_SET_SELECTION_OWNER      :: u8(22)
OP_GET_SELECTION_OWNER      :: u8(23)
OP_CONVERT_SELECTION        :: u8(24)
OP_SEND_EVENT               :: u8(25)
OP_GRAB_POINTER             :: u8(26)
OP_UNGRAB_POINTER           :: u8(27)
OP_GRAB_SERVER              :: u8(36)
OP_UNGRAB_SERVER            :: u8(37)
OP_TRANSLATE_COORDINATES    :: u8(40)
OP_SET_INPUT_FOCUS          :: u8(42)
OP_GET_INPUT_FOCUS          :: u8(43)
OP_CREATE_GC                :: u8(55)
OP_FREE_GC                  :: u8(60)
OP_PUT_IMAGE                :: u8(72)
OP_QUERY_EXTENSION          :: u8(98)
OP_GET_KEYBOARD_MAPPING     :: u8(101)
OP_KILL_CLIENT              :: u8(113)

// Predefined atoms (X11 protocol, appendix B).
ATOM_PRIMARY             :: Atom(1)
ATOM_SECONDARY           :: Atom(2)
ATOM_ARC                 :: Atom(3)
ATOM_ATOM                :: Atom(4)
ATOM_BITMAP              :: Atom(5)
ATOM_CARDINAL            :: Atom(6)
ATOM_COLORMAP            :: Atom(7)
ATOM_CURSOR              :: Atom(8)
ATOM_CUT_BUFFER0         :: Atom(9)
ATOM_CUT_BUFFER1         :: Atom(10)
ATOM_CUT_BUFFER2         :: Atom(11)
ATOM_CUT_BUFFER3         :: Atom(12)
ATOM_CUT_BUFFER4         :: Atom(13)
ATOM_CUT_BUFFER5         :: Atom(14)
ATOM_CUT_BUFFER6         :: Atom(15)
ATOM_CUT_BUFFER7         :: Atom(16)
ATOM_DRAWABLE            :: Atom(17)
ATOM_FONT                :: Atom(18)
ATOM_INTEGER             :: Atom(19)
ATOM_PIXMAP              :: Atom(20)
ATOM_POINT               :: Atom(21)
ATOM_RECTANGLE           :: Atom(22)
ATOM_RESOURCE_MANAGER    :: Atom(23)
ATOM_RGB_COLOR_MAP       :: Atom(24)
ATOM_RGB_BEST_MAP        :: Atom(25)
ATOM_RGB_BLUE_MAP        :: Atom(26)
ATOM_RGB_DEFAULT_MAP     :: Atom(27)
ATOM_RGB_GRAY_MAP        :: Atom(28)
ATOM_RGB_GREEN_MAP       :: Atom(29)
ATOM_RGB_RED_MAP         :: Atom(30)
ATOM_STRING              :: Atom(31)
ATOM_VISUALID            :: Atom(32)
ATOM_WINDOW              :: Atom(33)
ATOM_WM_COMMAND          :: Atom(34)
ATOM_WM_HINTS            :: Atom(35)
ATOM_WM_CLIENT_MACHINE   :: Atom(36)
ATOM_WM_ICON_NAME        :: Atom(37)
ATOM_WM_ICON_SIZE        :: Atom(38)
ATOM_WM_NAME             :: Atom(39)
ATOM_WM_NORMAL_HINTS     :: Atom(40)
ATOM_WM_SIZE_HINTS       :: Atom(41)
ATOM_WM_ZOOM_HINTS       :: Atom(42)
ATOM_MIN_SPACE           :: Atom(43)
ATOM_NORM_SPACE          :: Atom(44)
ATOM_MAX_SPACE           :: Atom(45)
ATOM_END_SPACE           :: Atom(46)
ATOM_SUPERSCRIPT_X       :: Atom(47)
ATOM_SUPERSCRIPT_Y       :: Atom(48)
ATOM_SUBSCRIPT_X         :: Atom(49)
ATOM_SUBSCRIPT_Y         :: Atom(50)
ATOM_UNDERLINE_POSITION  :: Atom(51)
ATOM_UNDERLINE_THICKNESS :: Atom(52)
ATOM_STRIKEOUT_ASCENT    :: Atom(53)
ATOM_STRIKEOUT_DESCENT   :: Atom(54)
ATOM_ITALIC_ANGLE        :: Atom(55)
ATOM_X_HEIGHT            :: Atom(56)
ATOM_QUAD_WIDTH          :: Atom(57)
ATOM_WEIGHT              :: Atom(58)
ATOM_POINT_SIZE          :: Atom(59)
ATOM_RESOLUTION          :: Atom(60)
ATOM_COPYRIGHT           :: Atom(61)
ATOM_NOTICE              :: Atom(62)
ATOM_FONT_NAME           :: Atom(63)
ATOM_FAMILY_NAME         :: Atom(64)
ATOM_FULL_NAME           :: Atom(65)
ATOM_CAP_HEIGHT          :: Atom(66)
ATOM_WM_CLASS            :: Atom(67)
ATOM_WM_TRANSIENT_FOR    :: Atom(68)

LAST_PREDEFINED_ATOM :: Atom(68)

// Names of the predefined atoms, index = atom. Seeds the atom cache.
PREDEFINED_ATOM_NAMES := [LAST_PREDEFINED_ATOM + 1]string {
	"", "PRIMARY", "SECONDARY", "ARC", "ATOM", "BITMAP", "CARDINAL", "COLORMAP", "CURSOR",
	"CUT_BUFFER0", "CUT_BUFFER1", "CUT_BUFFER2", "CUT_BUFFER3", "CUT_BUFFER4", "CUT_BUFFER5",
	"CUT_BUFFER6", "CUT_BUFFER7", "DRAWABLE", "FONT", "INTEGER", "PIXMAP", "POINT", "RECTANGLE",
	"RESOURCE_MANAGER", "RGB_COLOR_MAP", "RGB_BEST_MAP", "RGB_BLUE_MAP", "RGB_DEFAULT_MAP",
	"RGB_GRAY_MAP", "RGB_GREEN_MAP", "RGB_RED_MAP", "STRING", "VISUALID", "WINDOW", "WM_COMMAND",
	"WM_HINTS", "WM_CLIENT_MACHINE", "WM_ICON_NAME", "WM_ICON_SIZE", "WM_NAME", "WM_NORMAL_HINTS",
	"WM_SIZE_HINTS", "WM_ZOOM_HINTS", "MIN_SPACE", "NORM_SPACE", "MAX_SPACE", "END_SPACE",
	"SUPERSCRIPT_X", "SUPERSCRIPT_Y", "SUBSCRIPT_X", "SUBSCRIPT_Y", "UNDERLINE_POSITION",
	"UNDERLINE_THICKNESS", "STRIKEOUT_ASCENT", "STRIKEOUT_DESCENT", "ITALIC_ANGLE", "X_HEIGHT",
	"QUAD_WIDTH", "WEIGHT", "POINT_SIZE", "RESOLUTION", "COPYRIGHT", "NOTICE", "FONT_NAME",
	"FAMILY_NAME", "FULL_NAME", "CAP_HEIGHT", "WM_CLASS", "WM_TRANSIENT_FOR",
}

// WM_SIZE_HINTS flags (ICCCM 4.1.2.3).
SIZE_HINT_US_POSITION :: u32(1 << 0)
SIZE_HINT_US_SIZE     :: u32(1 << 1)
SIZE_HINT_P_POSITION  :: u32(1 << 2)
SIZE_HINT_P_SIZE      :: u32(1 << 3)
SIZE_HINT_P_MIN_SIZE  :: u32(1 << 4)
SIZE_HINT_P_MAX_SIZE  :: u32(1 << 5)
SIZE_HINT_P_RESIZE_INC :: u32(1 << 6)
SIZE_HINT_P_ASPECT    :: u32(1 << 7)
SIZE_HINT_P_BASE_SIZE :: u32(1 << 8)
SIZE_HINT_P_WIN_GRAVITY :: u32(1 << 9)

// WM_HINTS flags (ICCCM 4.1.2.4).
WM_HINT_INPUT         :: u32(1 << 0)
WM_HINT_STATE         :: u32(1 << 1)
WM_HINT_ICON_PIXMAP   :: u32(1 << 2)
WM_HINT_ICON_WINDOW   :: u32(1 << 3)
WM_HINT_ICON_POSITION :: u32(1 << 4)
WM_HINT_ICON_MASK     :: u32(1 << 5)
WM_HINT_WINDOW_GROUP  :: u32(1 << 6)
WM_HINT_URGENCY       :: u32(1 << 8)

// WM_STATE / WM_HINTS.initial_state values.
WM_STATE_WITHDRAWN :: u32(0)
WM_STATE_NORMAL    :: u32(1)
WM_STATE_ICONIC    :: u32(3)

// _MOTIF_WM_HINTS flags and decorations.
MOTIF_HINT_FUNCTIONS   :: u32(1 << 0)
MOTIF_HINT_DECORATIONS :: u32(1 << 1)
MOTIF_HINT_INPUT_MODE  :: u32(1 << 2)
MOTIF_HINT_STATUS      :: u32(1 << 3)
MOTIF_DECOR_ALL        :: u32(1 << 0)
MOTIF_DECOR_BORDER     :: u32(1 << 1)
MOTIF_DECOR_TITLE      :: u32(1 << 3)

// GrabPointer
GRAB_MODE_SYNC  :: u8(0)
GRAB_MODE_ASYNC :: u8(1)
GRAB_STATUS_SUCCESS :: u8(0) // also: 1 AlreadyGrabbed, 2 InvalidTime, 3 NotViewable, 4 Frozen
