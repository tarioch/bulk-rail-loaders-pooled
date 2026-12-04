local util = require("util")

local silo_share = settings.startup["mbrlp-silo-capacity"].value
local max_silos = settings.startup["mbrlp-max-silos"].value

-- Visible silo: a proxy-container window onto the station's shared pool.
-- It has no inventory of its own; all interactions (players, inserters,
-- circuit reads) are forwarded to the pool container at runtime.
local silo = {
    type = "proxy-container",
    name = "mbrlp-silo",
    icon = "__modern-bulk-rail-loader-pooled__/graphics/icon-silo.png",
    icon_size = 64,
    flags = {"player-creation"},
    minable = {mining_time = 1, result = "mbrlp-silo", count = 0},
    max_health = 350,
    collision_box = {{-1.8, -1.8}, {1.8, 1.8}},
    -- Silos sit on the track. The default container mask shares the item and
    -- object layers with rails, so a silo ghost could neither be placed over
    -- a rail nor revived onto one. Keep colliding with other buildings
    -- (is_object) and characters, but not with rails or trains.
    collision_mask = {layers = {is_object = true, player = true}},
    selection_box = {{-1.85, -1.85}, {1.85, 1.85}},
    draw_inventory_content = true,
    circuit_wire_max_distance = 9,
    -- Hook red/green wires near the top-right corner instead of the entity
    -- centre. One point has to fit all four looks: it lands on
    -- the hopper frame of the loader and on the stone rim of the unloader,
    -- clear of the grate and the rails.
    circuit_connector = {{
        points = {
            wire = {red = {1.4, -1.55}, green = {1.62, -1.55}},
            shadow = {red = {1.6, -1.35}, green = {1.82, -1.35}}
        }
    }},
    -- keep the alt-mode content icons small and on the entity itself
    -- (they overlay the tipper grate / hopper instead of floating above)
    icon_draw_specification = {shift = {0, 0.4}, scale = 0.8, scale_for_many = 1.2}
}

-- The silo faces along its track: north/south for vertical track, east/west
-- for horizontal track. The art is an integration patch so it can be drawn
-- on its own render layer, and ghosts and blueprints show it too.
local function art(name, width, height, shift)
    return {
        filename = "__modern-bulk-rail-loader-pooled__/graphics/" .. name .. ".png",
        width = width,
        height = height,
        scale = 0.5,
        shift = shift
    }
end

local function four_way(prefix, width, height, shift)
    local vertical = art(prefix .. "-vertical", width, height, shift)
    local horizontal = art(prefix .. "-horizontal", width, height, shift)
    return {north = vertical, east = horizontal, south = vertical, west = horizontal}
end

silo.direction_count = 4
silo.circuit_connector = {
    silo.circuit_connector[1], silo.circuit_connector[1],
    silo.circuit_connector[1], silo.circuit_connector[1]
}
silo.picture = util.empty_sprite()

-- Loading silo: a hopper structure straddling the wagon.
silo.integration_patch = four_way("loader", 376, 420, util.by_pixel(0, -16))
silo.integration_patch_render_layer = "higher-object-above"

-- Unloading silo: a tipper grate under the wagon, covering the ties but
-- drawn under the rail metal.
local unload_silo = table.deepcopy(silo)
unload_silo.name = "mbrlp-silo-unload"
unload_silo.icon = "__modern-bulk-rail-loader-pooled__/graphics/icon-silo-unload.png"
unload_silo.placeable_by = {item = "mbrlp-silo", count = 1}
unload_silo.integration_patch = four_way("unloader", 256, 256, nil)
unload_silo.integration_patch_render_layer = "ground-patch-higher2"

-- Hidden shared inventory, one per station. Capacity for the maximum silo
-- count; the usable size is clamped at runtime with set_bar().
local pool = {
    type = "container",
    name = "mbrlp-pool",
    icon = "__base__/graphics/icons/steel-chest.png",
    icon_size = 64,
    hidden = true,
    flags = {
        "placeable-off-grid", "not-on-map", "not-blueprintable",
        "not-deconstructable", "no-copy-paste", "not-upgradable", "not-flammable"
    },
    max_health = 100,
    collision_box = {{0, 0}, {0, 0}},
    collision_mask = {layers = {}},
    selectable_in_game = false,
    inventory_type = "with_bar",
    inventory_size = silo_share * max_silos,
    picture = util.empty_sprite()
}

local silo_item = {
    type = "item",
    name = "mbrlp-silo",
    icon = "__modern-bulk-rail-loader-pooled__/graphics/icon-silo.png",
    icon_size = 64,
    subgroup = "storage",
    order = "b[storage]-c[mbrlp-silo]",
    place_result = "mbrlp-silo",
    stack_size = 50
}

-- Invisible inserter so Cybersyn's stop-layout scan recognises the silos as
-- loading equipment. Only ever created when Cybersyn is present.
local invisible_inserter = table.deepcopy(data.raw["inserter"]["fast-inserter"])
invisible_inserter.name = "mbrlp-invisible-inserter"
invisible_inserter.minable = nil
invisible_inserter.next_upgrade = nil
invisible_inserter.fast_replaceable_group = nil
invisible_inserter.collision_box = {{-0.15, -0.15}, {0.15, 0.15}}
invisible_inserter.selection_box = {{-0.1, -0.1}, {0.1, 0.1}}
invisible_inserter.selectable_in_game = false
invisible_inserter.energy_source = {type = "void"}
local empty_picture = {
    filename = "__core__/graphics/empty.png",
    priority = "extra-high",
    width = 1,
    height = 1,
    frame_count = 1
}
invisible_inserter.hand_base_picture = empty_picture
invisible_inserter.hand_closed_picture = empty_picture
invisible_inserter.hand_open_picture = empty_picture
invisible_inserter.hand_base_shadow = empty_picture
invisible_inserter.hand_closed_shadow = empty_picture
invisible_inserter.hand_open_shadow = empty_picture
invisible_inserter.platform_picture = {sheet = empty_picture}
invisible_inserter.draw_held_item = false
invisible_inserter.draw_inserter_arrow = false
invisible_inserter.flags = {
    "not-on-map", "hide-alt-info",
    "not-blueprintable", "not-deconstructable", "no-copy-paste", "not-upgradable"
}

data:extend{silo, unload_silo, pool, silo_item, invisible_inserter}
