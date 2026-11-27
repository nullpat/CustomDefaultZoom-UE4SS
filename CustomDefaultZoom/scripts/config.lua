return {
    -- Set the keybinds for map screen https://docs.ue4ss.com/lua-api/table-definitions/key.html
    mapKeybinds = {
        { KeyName = FName("M", 1) },
        { KeyName = FName("Gamepad_DPad_Down", 1) },
    },

    -- Set the default zoom level. Range is from 0.5 (max zoom out) to 1.49 (max zoom in) to 1.5 (opens local map instead of world map)
    mapZoom = 0.5,

    -- How long map key must be held before it counts as a long press and opens local map
    longPressMs = 150,

    -- Set debug to 1 to output logs to UE4SS.log
    debug = 0
}
