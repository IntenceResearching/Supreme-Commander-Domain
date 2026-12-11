-- Domain actions are intentionally unbound by default so this prototype
-- cannot collide with an existing player's hotkeys.
if keyActions then
    keyActions.faf_base_domains_e2_create = {
        action = 'UI_Lua import("/lua/keymap/misckeyactions.lua").FafBaseDomainsE2ToggleDrawMode()',
        category = "mods",
    }

    keyActions.faf_base_domains_e2_remove = {
        action = 'UI_Lua import("/lua/keymap/misckeyactions.lua").FafBaseDomainsE2ToggleDeleteMode()',
        category = "mods",
    }

    keyActions.faf_base_domains_e3_staff = {
        action = 'UI_Lua import("/lua/keymap/misckeyactions.lua").FafBaseDomainsE3ToggleStaffMode()',
        category = "mods",
    }
end
