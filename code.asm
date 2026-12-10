// user/apps/code/code.asm — Standalone Native Hydro Code.app Executable (GEX1, Dual-Arch, 100% PIC, Strict W^X)
// Handles (Spec 14 §5):
//   Slot 0..2: Self Proc / VmSpace / Job
//   Slot 3:    HANDLE_WINDOW (ChannelEnd to porygon.gex)
//   Slot 4:    HANDLE_FONTS  (RO VmObj of fonts.gfnt — supports raw or 8-byte length prefix)
//   Slot 5:    HANDLE_ICONS  (RO VmObj of icons.gvp / core_icons.gvp — supports raw or 8-byte length prefix)
//   Slot 8:    HANDLE_STORAGE_DIR (optional Storage Protocol v1 ChannelEnd to storage.gex)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/unicode.asm" as unicode
import "std/gfx/blit.asm" as blit
import "std/compress/deflate.asm" as deflate
import "std/enc/codec.asm" as codec
import "std/gfx/png.asm" as png
import "user/lib/system_calls.asm" as usys
import "user/lib/storage.asm" as storage
import "user/gfs/protocol/storage_protocol.asm" as sproto
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/lib/gfx/vector.asm" as vector
import "user/lib/rayquaza/protocol.asm" as proto
import "user/lib/rayquaza/client.asm" as window
import "user/lib/rayquaza/runtime.asm" as rt
import "user/apps/code/code_core.asm" as core

export _start

// ============================================================================
// Machine-Checked Dual-Arch Contracts (`sysv_x64` + `aapcs64`)
// ============================================================================

contract init_assets
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

contract init_storage
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 2048
    stack_net 0
end

contract scan_dir_to_tree
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 6144
    stack_net 0
end

contract populate_file_tree
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7168
    stack_net 0
end

contract gfs_load_path
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7168
    stack_net 0
end

contract gfs_load_active
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7680
    stack_net 0
end

contract gfs_save_file
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 8192
    stack_net 0
end

contract flush_frame
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 6144
    stack_net 0
end

contract do_reload
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 8192
    stack_net 0
end

contract sync_cursor
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract open_tree_file
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7680
    stack_net 0
end

contract open_path_file
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7680
    stack_net 0
end

contract dispatch_outcome
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 9216
    stack_net 0
end

contract handle_window_event
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 10240
    stack_net 0
end

// ============================================================================
// Constants & Runtime State Layout
// ============================================================================

HANDLE_STORAGE_DIR = (1 << 16) | 8
KEY_WINDOW         = 1
FONT_CACHE_BYTES   = 262144                 // >= font.MIN_CACHE_BYTES (192,512 B)
VEC_SCRATCH_BYTES  = 2097152                // 2 MiB GVEC v1 Retina live preview & icon rasterizer scratch

struct RuntimeState, layout=c
    pool:          rt.SurfacePool           // +0x00 (88 B: backing VmObj, old pool, native_w/h, cursor)
    port_h:        u64                      // +0x58  main window event Port
    fs_port_h:     u64                      // +0x60  optional Port slot passed to storage.*
    fonts_va:      u64                      // +0x68 prefix-stripped Slot 4 data_ptr from rt.map_ro_asset_vmo (fallback only, never unmapped)
    fonts_map_len: u64                      // +0x70 prefix-stripped Slot 4 data_len from rt.map_ro_asset_vmo (fallback only, never unmapped)
    icons_va:      u64                      // +0x78
    icons_map_len: u64                      // +0x80
    config_serial:    u32                   // +0x88
    has_fonts:        u32                   // +0x8C
    has_storage:      u32                   // +0x90
    should_exit:      u32                   // +0x94
    custom_font_vmo:  u64                   // +0x98
    custom_font_va:   u64                   // +0xA0
    custom_font_mlen: u64                   // +0xA8
end
assert RuntimeState.SIZE == 0xB0
assert RuntimeState.ALIGN == 8

// ============================================================================
// Read-Only Data & BSS
// ============================================================================

STR_LOADED_LEN     = 11
STR_NEW_LEN        = 24
STR_NO_GFS_LEN     = 26
STR_SAVE_ERR_LEN   = 11
STR_OPEN_ERR_LEN   = 19
STR_RO_FILE_LEN    = 25
STR_RO_DIR_LEN     = 16
STR_CUT_LIM_LEN    = 28
STR_COPY_LIM_LEN   = 30

region rodata, alloc, align=8
    str_init_title:   byte "startup.lua - Code", 0
    str_app_id:       byte "groudon.code", 0
    str_home_dir:     byte "Home", 0
    str_home_lbl:     byte "/Home", 0
    str_settings_dir: byte "Settings", 0
    str_settings_lbl: byte "/Settings", 0
    str_apps_dir:     byte "Applications", 0
    str_apps_lbl:     byte "/Applications", 0
    str_loaded:       byte "Loaded file"
    assert $ - str_loaded == STR_LOADED_LEN
    byte 0
    str_new_file:     byte "New file (not saved yet)"
    assert $ - str_new_file == STR_NEW_LEN
    byte 0
    str_no_gfs:       byte "No storage folder attached"
    assert $ - str_no_gfs == STR_NO_GFS_LEN
    byte 0
    str_save_err:     byte "Save failed"
    assert $ - str_save_err == STR_SAVE_ERR_LEN
    byte 0
    str_open_err:     byte "Could not open file"
    assert $ - str_open_err == STR_OPEN_ERR_LEN
    byte 0
    str_ro_file:      byte "Read-only (file > 32 KiB)"
    assert $ - str_ro_file == STR_RO_FILE_LEN
    byte 0
    str_ro_dir:       byte "Read-only folder"
    assert $ - str_ro_dir == STR_RO_DIR_LEN
    byte 0
    str_cut_limit:    byte "Selection > 1 KiB: cut limit"
    assert $ - str_cut_limit == STR_CUT_LIM_LEN
    byte 0
    str_copy_limit:   byte "Copied 1 KiB (clipboard limit)"
    assert $ - str_copy_limit == STR_COPY_LIM_LEN
    byte 0

    emit unicode.rodata
    emit deflate.rodata
    emit codec.rodata
    emit png.rodata
    emit math.rodata
    emit color.rodata
    emit vector.rodata
    emit core.rodata
end

region bss, write, nobits, align=16
    rstate:          reserve u8[RuntimeState.SIZE]
    render_res:      reserve u8[core.RenderResources.SIZE]
    code_state:      reserve u8[core.State.SIZE]
    all_texts:       reserve u8[core.MAX_TABS * core.TEXT_CAP]
    all_lines:       reserve u32[core.MAX_TABS * core.MAX_LINES]
    all_undos:       reserve u8[core.MAX_TABS * core.UNDO_CAP * core.UndoEntry.SIZE]
    font_svc:        reserve u8[font.Service.SIZE]
    font_cache:      reserve u8[FONT_CACHE_BYTES]
    vec_scratch:     reserve u8[VEC_SCRATCH_BYTES]
    open_req:        reserve u8[proto.OpenRequest.SIZE]
    ev_rx_buf:       reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    rx_handle:       reserve u64[1]
    port_evs:        reserve u8[16 * ipc.PortEvent.SIZE]
    damage_rects:    reserve u8[proto.MAX_DAMAGE_RECTS * proto.DamageRect.SIZE]
    clip_buf:        reserve u8[1024]
    dir_list_buf:    reserve u8[3840]
    path_scratch:    reserve u8[256]
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // init_assets() — maps optional Slot 4 (fonts.gfnt) and Slot 5 (icons.gvp) via rt.map_ro_asset_vmo
    align 4
    init_assets:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
                addr @t0, render_res
                t1 = 0
                mem64[t0 + core.RenderResources.fonts] = t1
                mem64[t0 + core.RenderResources.icons_pack] = t1
                mem64[t0 + core.RenderResources.icons_len] = t1
                addr @t1, vec_scratch
                mem64[t0 + core.RenderResources.scratch] = t1
                movi @t1, VEC_SCRATCH_BYTES
                mem64[t0 + core.RenderResources.scratch_len] = t1

                movi @a0, proto.HANDLE_FONTS
                movi @a1, rt.MAGIC_GFNT
                a2 = 32
                a3 = 1
                invoke rt.map_ro_asset_vmo
                if r0 ~= 0 then
                    addr @t0, rstate
                    mem64[t0 + RuntimeState.fonts_va] = r0
                    mem64[t0 + RuntimeState.fonts_map_len] = r1
                    a2 := r1
                    a1 := r0
                    addr @a0, font_svc
                    addr @a3, font_cache
                    movi @a4, FONT_CACHE_BYTES
                    invoke font.init
                    if r0 == font.OK then
                        addr @t0, rstate
                        t1 = 1
                        mem32[t0 + RuntimeState.has_fonts] = t1:32
                        addr @t0, render_res
                        addr @t1, font_svc
                        mem64[t0 + core.RenderResources.fonts] = t1
                    end
                end

                movi @a0, proto.HANDLE_ICONS
                movi @a1, rt.MAGIC_GVP2
                a2 = 32
                a3 = 1
                invoke rt.map_ro_asset_vmo
                if r0 ~= 0 then
                    addr @t0, rstate
                    mem64[t0 + RuntimeState.icons_va] = r0
                    mem64[t0 + RuntimeState.icons_map_len] = r1
                    addr @t0, render_res
                    mem64[t0 + core.RenderResources.icons_pack] = r0
                    mem64[t0 + core.RenderResources.icons_len] = r1
                end
            end
            ret
        end

    // init_storage() — probes canonical Slot 8 (HANDLE_STORAGE_DIR ChannelEnd) and verifies with storage.get_volume_info
    align 4
    init_storage:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, locals(vol_info: u8[sproto.VolumeInfo.SIZE]), align 16
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_STORAGE_DIR
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                r0 &= 0xFFFF
                if r0 ~= typ.OBJ_CHANNEL_END then
                    goto .done
                end

                movi @a0, HANDLE_STORAGE_DIR
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                addr_stack @a2, frame.vol_info
                invoke storage.get_volume_info
                if r0 ~= err.OK then
                    goto .done
                end

                addr @t0, rstate
                t1 = 1
                mem32[t0 + RuntimeState.has_storage] = t1:32
            .done:
            end
            ret
        end

    // scan_dir_to_tree(dir_id, prefix_ptr, prefix_len) — appends all files in dir_id to sidebar tree via storage.list_directory
    align 4
    scan_dir_to_tree:
        do
            let dir_id @ abi.s0, pfx_p @ abi.s1, pfx_l @ abi.s2, page_len @ abi.s3, off @ abi.s4, rec_sz @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(cursor: u8[sproto.DirectoryCursor.SIZE]), align 16
                dir_id := a0
                pfx_p := a1
                pfx_l := a2

                addr_stack @t0, frame.cursor
                t1 = 0
                mem64[t0 + sproto.DirectoryCursor.primary] = t1
                mem64[t0 + sproto.DirectoryCursor.secondary] = t1

            .page_loop:
                movi @a0, HANDLE_STORAGE_DIR
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                a2 := dir_id
                addr_stack @a3, frame.cursor
                addr @a4, dir_list_buf
                movi @a5, 3824
                invoke storage.list_directory
                if r1 ~= err.OK then
                    goto .done
                end
                page_len := r0
                if page_len == 0 then
                    goto .done
                end

                off = 0
            .entry_loop:
                t0 := off
                t0 += sproto.DirectoryListEntry.SIZE
                if t0 >u page_len then
                    goto .next_page
                end

                addr @t0, dir_list_buf
                t0 += off
                a3:32 = mem32[t0 + sproto.DirectoryListEntry.inline_name_bytes]
                rec_sz := a3
                rec_sz += 7
                movi @t1, ~7
                rec_sz &= t1
                rec_sz += sproto.DirectoryListEntry.SIZE

                t1 := off
                t1 += rec_sz
                if t1 >u page_len then
                    goto .next_page
                end

                t1 = mem16[t0 + sproto.DirectoryListEntry.kind]
                if t1 == sproto.OBJECT_KIND_FILE then
                    if a3 ~= 0 then
                        // Build full relative path into path_scratch: [prefix/]name
                        addr @a4, path_scratch
                        a5 = 0
                        if pfx_l ~= 0 then
                            a1 = 0
                            while a1 <u pfx_l do
                                if a5 >=u 254 then
                                    break
                                end
                                t1 = mem8[pfx_p + a1]
                                mem8[a4 + a5] = t1
                                a1 += 1
                                a5 += 1
                            end
                            if a5 <u 255 then
                                t1 = '/'
                                mem8[a4 + a5] = t1
                                a5 += 1
                            end
                        end
                        a2 := t0
                        a2 += sproto.DirectoryListEntry.SIZE
                        a1 = 0
                        while a1 <u a3 do
                            if a5 >=u 255 then
                                break
                            end
                            t1 = mem8[a2 + a1]
                            mem8[a4 + a5] = t1
                            a1 += 1
                            a5 += 1
                        end
                        addr @a0, code_state
                        a1 = 1              // is_dir=0, indent=1
                        invoke core.tree_add_item
                    end
                end

                off += rec_sz
                goto .entry_loop

            .next_page:
                addr_stack @t0, frame.cursor
                t1 = mem64[t0 + sproto.DirectoryCursor.primary]
                a0 = mem64[t0 + sproto.DirectoryCursor.secondary]
                t1 |= a0
                if t1 ~= 0 then
                    goto .page_loop
                end
            .done:
            end
            ret
        end

    // populate_file_tree() — populates sidebar with /Home, /Settings, and /Applications from Slot 8 Storage Protocol v1 (or demo tree if diskless)
    align 4
    populate_file_tree:
        do
            let sub_id @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, locals(info: u8[sproto.ObjectInfo.SIZE]), align 16
                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.has_storage]
                if t1:32 == 0 then
                    addr @a0, code_state
                    invoke core.seed_demo_tree
                    goto .done
                end

                addr @a0, code_state
                invoke core.tree_clear

                // 1. `/Home`
                movi @a0, HANDLE_STORAGE_DIR
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                a2 = 0
                addr @a3, str_home_dir
                a4 = 4
                addr_stack @a5, frame.info
                invoke storage.open_path
                if r0 == err.OK then
                    addr_stack @t0, frame.info
                    t1 = mem16[t0 + sproto.ObjectInfo.kind]
                    if t1 == sproto.OBJECT_KIND_DIRECTORY then
                        sub_id = mem64[t0 + sproto.ObjectInfo.object_id]
                        addr @a0, code_state
                        movi @a1, (1 << 8) | 0
                        addr @a2, str_home_lbl
                        a3 = 5
                        addr @a4, str_home_dir
                        a5 = 4
                        invoke core.tree_add_item

                        a0 := sub_id
                        addr @a1, str_home_dir
                        a2 = 4
                        invoke scan_dir_to_tree
                    end
                end

                // 2. `/Settings`
                movi @a0, HANDLE_STORAGE_DIR
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                a2 = 0
                addr @a3, str_settings_dir
                a4 = 8
                addr_stack @a5, frame.info
                invoke storage.open_path
                if r0 == err.OK then
                    addr_stack @t0, frame.info
                    t1 = mem16[t0 + sproto.ObjectInfo.kind]
                    if t1 == sproto.OBJECT_KIND_DIRECTORY then
                        sub_id = mem64[t0 + sproto.ObjectInfo.object_id]
                        addr @a0, code_state
                        movi @a1, (1 << 8) | 0
                        addr @a2, str_settings_lbl
                        a3 = 9
                        addr @a4, str_settings_dir
                        a5 = 8
                        invoke core.tree_add_item

                        a0 := sub_id
                        addr @a1, str_settings_dir
                        a2 = 8
                        invoke scan_dir_to_tree
                    end
                end

                // 3. `/Applications`
                movi @a0, HANDLE_STORAGE_DIR
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                a2 = 0
                addr @a3, str_apps_dir
                a4 = 12
                addr_stack @a5, frame.info
                invoke storage.open_path
                if r0 == err.OK then
                    addr_stack @t0, frame.info
                    t1 = mem16[t0 + sproto.ObjectInfo.kind]
                    if t1 == sproto.OBJECT_KIND_DIRECTORY then
                        sub_id = mem64[t0 + sproto.ObjectInfo.object_id]
                        addr @a0, code_state
                        movi @a1, (1 << 8) | 0
                        addr @a2, str_apps_lbl
                        a3 = 13
                        addr @a4, str_apps_dir
                        a5 = 12
                        invoke core.tree_add_item

                        a0 := sub_id
                        addr @a1, str_apps_dir
                        a2 = 12
                        invoke scan_dir_to_tree
                    end
                end
            .done:
            end
            ret
        end

    // gfs_load_path(path_ptr, path_len, open_new_tab) -> ret0 = 0 fail, 1 loaded, 2 loaded read-only (>32 KiB)
    align 4
    gfs_load_path:
        do
            let pp @ abi.s0, pl @ abi.s1, new_t @ abi.s2, file_id @ abi.s3, fsize @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(vmo_h: u64, map_va: u64, map_len: u64, loaded_ok: u64, is_trunc: u64, info: u8[sproto.ObjectInfo.SIZE]), align 16
                pp := a0
                pl := a1
                new_t := a2
                file_id = 0
                fsize = 0
                t0 = 0
                mem64[stack + frame.vmo_h] = t0
                mem64[stack + frame.map_va] = t0
                mem64[stack + frame.map_len] = t0
                mem64[stack + frame.loaded_ok] = t0
                mem64[stack + frame.is_trunc] = t0

                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.has_storage]
                if t1:32 == 0 then
                    goto .cleanup
                end
                if pl == 0 then
                    goto .cleanup
                end

                movi @a0, HANDLE_STORAGE_DIR
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                a2 = 0
                a3 := pp
                a4 := pl
                addr_stack @a5, frame.info
                invoke storage.open_path
                if r0 ~= err.OK then
                    goto .cleanup
                end

                addr_stack @t0, frame.info
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_FILE then
                    goto .cleanup
                end
                file_id = mem64[t0 + sproto.ObjectInfo.object_id]
                fsize = mem64[t0 + sproto.ObjectInfo.size_bytes]
                movi @t0, core.TEXT_CAP - 1
                if fsize >u t0 then
                    fsize := t0
                    a0 = 1
                    mem64[stack + frame.is_trunc] = a0
                end

                if fsize == 0 then
                    if new_t ~= 0 then
                        addr @a0, code_state
                        a1 := pp
                        a2 := pl
                        a3 = 0
                        a4 = 0
                        invoke core.open_or_focus_tab
                    else
                        addr @a0, code_state
                        a1 = 0
                        a2 = 0
                        invoke core.load_document
                    end
                    t0 = 1
                    mem64[stack + frame.loaded_ok] = t0
                    goto .cleanup
                end

                movi @a0, HANDLE_STORAGE_DIR
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                a2 := file_id
                addr_stack @a3, frame.vmo_h
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    goto .cleanup
                end

                t1 := fsize
                t1 += 4095
                movi @t0, typ.PAGE_MASK
                t1 &= t0
                mem64[stack + frame.map_len] = t1

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 = mem64[stack + frame.vmo_h]
                a3 = 0
                a4 := t1
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .cleanup
                end
                mem64[stack + frame.map_va] = r0

                if new_t ~= 0 then
                    a3 := r0
                    addr @a0, code_state
                    a1 := pp
                    a2 := pl
                    a4 := fsize
                    invoke core.open_or_focus_tab
                else
                    a1 := r0
                    addr @a0, code_state
                    a2 := fsize
                    invoke core.load_document
                end

                t0 = mem64[stack + frame.is_trunc]
                if t0 ~= 0 then
                    addr @a0, code_state
                    a1 = 1
                    invoke core.set_active_read_only
                    addr @a0, code_state
                    addr @a1, str_ro_file
                    a2 = STR_RO_FILE_LEN
                    invoke core.set_status
                    t0 = 2
                    mem64[stack + frame.loaded_ok] = t0
                else
                    t0 = 1
                    mem64[stack + frame.loaded_ok] = t0
                end

            .cleanup:
                a0 = mem64[stack + frame.vmo_h]
                a1 = mem64[stack + frame.map_va]
                a2 = mem64[stack + frame.map_len]
                invoke rt.free_vmo
                r0 = mem64[stack + frame.loaded_ok]
            end
            ret
        end

    // gfs_load_active() -> ret0 = 1 if loaded active tab path from storage.gex
    align 4
    gfs_load_active:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0
            frame save abi.lr, locals(plen: u32), align 16
                addr @a0, code_state
                addr_stack @a1, frame.plen
                invoke core.get_active_path
                a0 := r0
                a1:32 = mem32[stack + frame.plen]
                a2 = 0
                invoke gfs_load_path
            end
            ret
        end

    // gfs_save_file() -> ret0 = 1 if window should close after save, 0 otherwise
    // Atomically commits active tab's text_buf via Storage Protocol v1 (storage.write_path_atomic)!
    align 4
    gfs_save_file:
        do
            let pptr @ abi.s0, plen @ abi.s1, tptr @ abi.s2, tlen @ abi.s3, save_err @ abi.s4, close_win @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(plen32: u32, tlen32: u32), align 16
                save_err = 0
                close_win = 0

                // Guard files > 32 KiB (read-only) against silent truncation-on-save!
                addr @a0, code_state
                invoke core.active_is_read_only
                if r0 ~= 0 then
                    addr @a0, code_state
                    invoke core.clear_close_after_save
                    addr @a0, code_state
                    addr @a1, str_ro_file
                    a2 = STR_RO_FILE_LEN
                    invoke core.set_status
                    goto .done
                end

                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.has_storage]
                if t1:32 == 0 then
                    addr @a0, code_state
                    invoke core.clear_close_after_save
                    addr @a0, code_state
                    addr @a1, str_no_gfs
                    a2 = STR_NO_GFS_LEN
                    invoke core.set_status
                    goto .done
                end

                addr @a0, code_state
                addr_stack @a1, frame.plen32
                invoke core.get_active_path
                pptr := r0
                plen:32 = mem32[stack + frame.plen32]
                if plen == 0 then
                    save_err = err.ERR_INVAL
                    goto .fail
                end

                addr @a0, code_state
                addr_stack @a1, frame.tlen32
                invoke core.get_active_text
                tptr := r0
                tlen:32 = mem32[stack + frame.tlen32]

                movi @a0, HANDLE_STORAGE_DIR
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                a2 := pptr
                a3 := plen
                a4 := tptr
                a5 := tlen
                invoke storage.write_path_atomic
                if r0 ~= err.OK then
                    save_err := r0
                    goto .fail
                end

                addr @a0, code_state
                invoke core.mark_saved
                close_win := r0
                invoke populate_file_tree
                goto .done

            .fail:
                addr @a0, code_state
                invoke core.clear_close_after_save
                t1 = err.ERR_ACCESS
                if save_err == t1 then
                    addr @a0, code_state
                    addr @a1, str_ro_dir
                    a2 = STR_RO_DIR_LEN
                    invoke core.set_status
                else
                    addr @a0, code_state
                    addr @a1, str_save_err
                    a2 = STR_SAVE_ERR_LEN
                    invoke core.set_status
                end
            .done:
                r0 := close_win
            end
            ret
        end

    // flush_frame() — repaints dirty regions and submits inline DamageRects via window.present_damage
    align 4
    flush_frame:
        do
            let slot_i @ abi.s0, dmg_cnt @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, rstate
            t1 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_va]
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, locals(surf: u8[blit.BlitSurface.SIZE]), align 16
                addr @t0, code_state
                t1:32 = mem32[t0 + core.State.title_changed]
                if t1:32 ~= 0 then
                    a0 = 0
                    mem32[t0 + core.State.title_changed] = a0:32
                    movi @a0, proto.HANDLE_WINDOW
                    movi @a1, core.State.title
                    a1 += t0
                    a2:32 = mem32[t0 + core.State.title_len]
                    invoke window.set_title
                end

                addr @a0, code_state
                invoke core.needs_full_repaint
                addr @t0, rstate
                slot_i:32 = mem32[t0 + RuntimeState.pool + rt.SurfacePool.cur_slot]
                if r0 ~= 0 then
                    slot_i ^= 1
                    mem32[t0 + RuntimeState.pool + rt.SurfacePool.cur_slot] = slot_i:32
                end

                a1 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_va]
                if slot_i ~= 0 then
                    t1 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.slot_stride]
                    a1 += t1
                end
                a2:32 = mem32[t0 + RuntimeState.pool + rt.SurfacePool.native_w]
                a3:32 = mem32[t0 + RuntimeState.pool + rt.SurfacePool.native_h]
                a4 := a2
                addr_stack @a0, frame.surf
                invoke blit.surface_init

                addr @a0, code_state
                addr_stack @a1, frame.surf
                addr @a2, render_res
                addr @a3, damage_rects
                invoke core.render_frame
                r0 = sext32(r0)
                if r0 <s 0 then
                    goto .done
                end
                dmg_cnt := r0

                addr @t0, rstate
                a2:32 = mem32[t0 + RuntimeState.pool + rt.SurfacePool.frame_seq]
                a2 += 1
                mem32[t0 + RuntimeState.pool + rt.SurfacePool.frame_seq] = a2:32
                a3:32 = mem32[t0 + RuntimeState.config_serial]
                movi @a0, proto.HANDLE_WINDOW
                a1 := slot_i
                if dmg_cnt == 0 then
                    a4 = 0
                    a5 = 0
                else
                    addr @a4, damage_rects
                    a5 := dmg_cnt
                end
                invoke window.present_damage

                addr @a0, rstate
                invoke rt.retire_old_pool
            .done:
            end
            ret
        end

    // do_reload() — reloads active tab file from GFS & refreshes file tree
    align 4
    do_reload:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.has_storage]
                if t1:32 == 0 then
                    addr @a0, code_state
                    addr @a1, str_no_gfs
                    a2 = STR_NO_GFS_LEN
                    invoke core.set_status
                    goto .done
                end
                invoke populate_file_tree
                invoke gfs_load_active
                if r0 == 1 then
                    addr @a0, code_state
                    addr @a1, str_loaded
                    a2 = STR_LOADED_LEN
                    invoke core.set_status
                elseif r0 == 0 then
                    addr @a0, code_state
                    addr @a1, str_new_file
                    a2 = STR_NEW_LEN
                    invoke core.set_status
                end
            .done:
            end
            ret
        end

    // sync_cursor() — reports cursor shape changes to Porygon via shared rt.sync_cursor
    align 4
    sync_cursor:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0
            frame save abi.lr, align 16
                addr @a0, code_state
                invoke core.desired_cursor
                a2 := r0
                addr @a0, rstate
                movi @a1, proto.HANDLE_WINDOW
                invoke rt.sync_cursor
            end
            ret
        end

    // open_tree_file(tree_idx) — opens clicked sidebar file from GFS (or demo sample if diskless)
    align 4
    open_tree_file:
        do
            let tidx @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, locals(plen: u32), align 16
                tidx:32 := a0:32
                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.has_storage]
                if t1:32 == 0 then
                    addr @a0, code_state
                    a1 := tidx
                    invoke core.open_demo_file
                    goto .done
                end
                addr @a0, code_state
                a1 := tidx
                addr_stack @a2, frame.plen
                invoke core.get_tree_path
                a0 := r0
                a1:32 = mem32[stack + frame.plen]
                a2 = 1
                invoke gfs_load_path
                if r0 == 1 then
                    addr @a0, code_state
                    addr @a1, str_loaded
                    a2 = STR_LOADED_LEN
                    invoke core.set_status
                elseif r0 == 0 then
                    addr @a0, code_state
                    addr @a1, str_open_err
                    a2 = STR_OPEN_ERR_LEN
                    invoke core.set_status
                end
            .done:
            end
            ret
        end

    // open_path_file() — opens typed path from inline Ctrl+O Open bar
    align 4
    open_path_file:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, locals(plen: u32), align 16
                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.has_storage]
                if t1:32 == 0 then
                    addr @a0, code_state
                    addr @a1, str_no_gfs
                    a2 = STR_NO_GFS_LEN
                    invoke core.set_status
                    goto .done
                end
                addr @a0, code_state
                addr_stack @a1, frame.plen
                invoke core.get_path_bar
                a0 := r0
                a1:32 = mem32[stack + frame.plen]
                a2 = 1
                invoke gfs_load_path
                if r0 == 1 then
                    addr @a0, code_state
                    addr @a1, str_loaded
                    a2 = STR_LOADED_LEN
                    invoke core.set_status
                elseif r0 == 0 then
                    addr @a0, code_state
                    addr @a1, str_open_err
                    a2 = STR_OPEN_ERR_LEN
                    invoke core.set_status
                end
            .done:
            end
            ret
        end

    // dispatch_outcome(action, aux, press_serial)
    align 4
    dispatch_outcome:
        do
            let act @ abi.s0, aux_v @ abi.s1, pser @ abi.s2, sel_len @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                act:32 := a0:32
                aux_v:32 := a1:32
                pser:32 := a2:32

                if act:32 == core.ACTION_CLOSE then
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.close
                    addr @t0, rstate
                    t1 = 1
                    mem32[t0 + RuntimeState.should_exit] = t1:32
                elseif act:32 == core.ACTION_TOGGLE_MAX then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 = proto.REQUEST_TOGGLE_MAX
                    invoke window.request_state
                elseif act:32 == core.ACTION_BEGIN_MOVE then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 := pser
                    invoke window.begin_move
                elseif act:32 == core.ACTION_BEGIN_RESIZE then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 := pser
                    a2 := aux_v
                    invoke window.begin_resize
                elseif act:32 == core.ACTION_SAVE then
                    invoke gfs_save_file
                    if r0 ~= 0 then
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.close
                        addr @t0, rstate
                        t1 = 1
                        mem32[t0 + RuntimeState.should_exit] = t1:32
                    else
                        invoke flush_frame
                    end
                elseif act:32 == core.ACTION_RELOAD then
                    invoke do_reload
                    invoke flush_frame
                elseif act:32 == core.ACTION_REPAINT then
                    invoke flush_frame
                elseif act:32 == core.ACTION_CLIPBOARD_COPY then
                    addr @a0, code_state
                    invoke core.selection_length
                    sel_len := r0
                    if sel_len ~= 0 then
                        if aux_v ~= 0 then
                            // Cut: refuse destructive deletion if > 1024 B (window.clipboard_set inline cap) or read-only!
                            addr @a0, code_state
                            invoke core.active_is_read_only
                            if r0 ~= 0 then
                                addr @a0, code_state
                                addr @a1, str_ro_file
                                a2 = STR_RO_FILE_LEN
                                invoke core.set_status
                                invoke flush_frame
                                goto .done_act
                            end
                            movi @t0, 1024
                            if sel_len >u t0 then
                                addr @a0, code_state
                                addr @a1, str_cut_limit
                                a2 = STR_CUT_LIM_LEN
                                invoke core.set_status
                                invoke flush_frame
                                goto .done_act
                            end
                        end
                        addr @a0, code_state
                        addr @a1, clip_buf
                        movi @a2, 1024
                        invoke core.copy_selection
                        if r0 ~= 0 then
                            a2 := r0
                            movi @a0, proto.HANDLE_WINDOW
                            addr @a1, clip_buf
                            invoke window.clipboard_set
                            if aux_v ~= 0 then
                                addr @a0, code_state
                                invoke core.cut_delete_selection
                                invoke flush_frame
                            else
                                movi @t0, 1024
                                if sel_len >u t0 then
                                    addr @a0, code_state
                                    addr @a1, str_copy_limit
                                    a2 = STR_COPY_LIM_LEN
                                    invoke core.set_status
                                    invoke flush_frame
                                end
                            end
                        end
                    end
                elseif act:32 == core.ACTION_CLIPBOARD_PASTE then
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.clipboard_get
                elseif act:32 == core.ACTION_OPEN_TREE_FILE then
                    a0 := aux_v
                    invoke open_tree_file
                    invoke flush_frame
                elseif act:32 == core.ACTION_OPEN_PATH then
                    invoke open_path_file
                    invoke flush_frame
                end
            .done_act:
            end
            ret
        end

    // handle_window_event(buf_ptr, blen, rx_handle)
    align 4
    handle_window_event:
        do
            let bufp @ abi.s0, blen @ abi.s1, kind @ abi.s2, rxh @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(out: u8[core.Outcome.SIZE], new_va: u64, new_mlen: u64), align 16
                bufp := a0
                blen := a1
                rxh := a2
                if blen <u proto.Header.SIZE then
                    goto .done
                end
                kind = mem16[bufp + proto.Header.kind]

                if kind == proto.EVENT_CONFIGURED then
                    if blen <u proto.ConfigureEvent.SIZE then
                        goto .done
                    end
                    addr @t0, rstate
                    t1:32 = mem32[bufp + proto.Header.serial]
                    mem32[t0 + RuntimeState.config_serial] = t1:32

                    movi @a0, proto.HANDLE_WINDOW
                    a1:32 = mem32[bufp + proto.Header.serial]
                    invoke window.ack_configure

                    addr @a0, code_state
                    a1 := bufp
                    addr @t0, render_res
                    a2 = mem64[t0 + core.RenderResources.fonts]
                    invoke core.configure

                    addr @a0, rstate
                    movi @a1, proto.HANDLE_WINDOW
                    a2:32 = mem32[bufp + proto.ConfigureEvent.native_width]
                    a3:32 = mem32[bufp + proto.ConfigureEvent.native_height]
                    a4 = 64
                    a5 = 64
                    invoke rt.ensure_pool_size
                    if r0 ~= 0 then
                        invoke flush_frame
                    end

                elseif kind == proto.EVENT_BUFFER_RELEASED then
                    addr @a0, rstate
                    invoke rt.retire_old_pool

                elseif kind == proto.EVENT_FOCUS then
                    addr @a0, code_state
                    a1:32 = mem32[bufp + proto.Header.aux]
                    invoke core.set_focus
                    invoke flush_frame

                elseif kind == proto.EVENT_POINTER then
                    if blen <u proto.PointerEvent.SIZE then
                        goto .done
                    end
                    invoke usys.u_clock_monotonic
                    a2 := r0
                    addr @a0, code_state
                    a1 := bufp
                    addr_stack @a3, frame.out
                    invoke core.on_pointer
                    invoke sync_cursor

                    addr_stack @t0, frame.out
                    a0:32 = mem32[t0 + core.Outcome.action]
                    a1:32 = mem32[t0 + core.Outcome.aux]
                    a2:32 = mem32[bufp + proto.PointerEvent.press_serial]
                    invoke dispatch_outcome

                elseif kind == proto.EVENT_KEY then
                    if blen <u proto.KeyEvent.SIZE then
                        goto .done
                    end
                    addr @a0, code_state
                    a1 := bufp
                    addr_stack @a2, frame.out
                    invoke core.on_key

                    addr_stack @t0, frame.out
                    a0:32 = mem32[t0 + core.Outcome.action]
                    a1:32 = mem32[t0 + core.Outcome.aux]
                    a2 = 0
                    invoke dispatch_outcome

                elseif kind == proto.EVENT_CLIPBOARD_DATA then
                    if blen >u proto.Header.SIZE then
                        t0 := blen
                        t0 -= proto.Header.SIZE
                        t1:32 = mem32[bufp + proto.Header.aux]
                        if t1 <u t0 then
                            t0 := t1
                        end
                        if t0 ~= 0 then
                            addr @a0, code_state
                            a1 := bufp
                            a1 += proto.Header.SIZE
                            a2 := t0
                            invoke core.paste_text
                            invoke flush_frame
                        end
                    end

                elseif kind == proto.EVENT_DROP then
                    if blen >=u proto.DropEvent.SIZE then
                        t0:32 = mem32[bufp + proto.DropEvent.kind]
                        if t0:32 == 2 then
                            t1:32 = mem32[bufp + proto.DropEvent.payload_len]
                            if t1:32 ~= 0 then
                                t0 := blen
                                t0 -= proto.DropEvent.SIZE
                                if t1 <=u t0 then
                                    a0 := bufp
                                    a0 += proto.DropEvent.SIZE
                                    a1 := t1
                                    a2 = 1
                                    invoke gfs_load_path
                                    if r0 == 1 then
                                        addr @a0, code_state
                                        addr @a1, str_loaded
                                        a2 = STR_LOADED_LEN
                                        invoke core.set_status
                                    elseif r0 == 0 then
                                        addr @a0, code_state
                                        addr @a1, str_open_err
                                        a2 = STR_OPEN_ERR_LEN
                                        invoke core.set_status
                                    end
                                    invoke flush_frame
                                end
                            end
                        end
                    end

                elseif kind == proto.EVENT_FONT_CHANGED then
                    if rxh ~= 0 then
                        a0 := rxh
                        movi @a1, rt.MAGIC_GFNT
                        a2 = 48
                        a3 = 1
                        addr_stack @a4, frame.new_va
                        addr_stack @a5, frame.new_mlen
                        invoke rt.map_ro_vmo_ex
                        if r0 ~= 0 then
                            a2 := r1
                            a1 := r0
                            addr @a0, font_svc
                            addr @a3, font_cache
                            movi @a4, FONT_CACHE_BYTES
                            invoke font.init
                            if r0 == font.OK then
                                addr @t0, rstate
                                t1 = 1
                                mem32[t0 + RuntimeState.has_fonts] = t1:32
                                addr @t0, render_res
                                addr @t1, font_svc
                                mem64[t0 + core.RenderResources.fonts] = t1

                                addr @t0, rstate
                                a1 = mem64[t0 + RuntimeState.fonts_va]
                                a2 = mem64[t0 + RuntimeState.fonts_map_len]
                                if a1 ~= 0 then
                                    if a2 ~= 0 then
                                        addr @a0, font_svc
                                        invoke font.set_fallback
                                    end
                                end

                                addr @t0, rstate
                                a0 = mem64[t0 + RuntimeState.custom_font_vmo]
                                a1 = mem64[t0 + RuntimeState.custom_font_va]
                                a2 = mem64[t0 + RuntimeState.custom_font_mlen]
                                invoke rt.free_vmo

                                addr @t0, rstate
                                mem64[t0 + RuntimeState.custom_font_vmo] = rxh
                                t1 = mem64[stack + frame.new_va]
                                mem64[t0 + RuntimeState.custom_font_va] = t1
                                t1 = mem64[stack + frame.new_mlen]
                                mem64[t0 + RuntimeState.custom_font_mlen] = t1
                                rxh = 0

                                // Mark font metrics & full editor buffer dirty so flush_frame recomputes metrics and repaints
                                addr @t0, code_state
                                movi @t1, core.State.font_metrics_dirty
                                t0 += t1
                                a0 = 1
                                mem8[t0] = a0
                                addr @t0, code_state
                                movi @t1, core.State.dirty_full
                                t0 += t1
                                mem32[t0] = a0:32
                                invoke flush_frame
                            else
                                a0 := rxh
                                a1 = mem64[stack + frame.new_va]
                                a2 = mem64[stack + frame.new_mlen]
                                invoke rt.free_vmo
                                rxh = 0
                            end
                        else
                            a0 := rxh
                            a1 = 0
                            a2 = 0
                            invoke rt.free_vmo
                            rxh = 0
                        end
                    end

                elseif kind == proto.EVENT_CLOSE_REQUESTED then
                    addr @a0, code_state
                    invoke core.on_close_requested
                    if r0 ~= 0 then
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.close
                        addr @t0, rstate
                        t1 = 1
                        mem32[t0 + RuntimeState.should_exit] = t1:32
                    else
                        invoke flush_frame
                    end
                end
            .done:
                if rxh ~= 0 then
                    a0 := rxh
                    a1 = 0
                    a2 = 0
                    invoke rt.free_vmo
                end
            end
            ret
        end

    // ---- Entry Point ----
    align 4
    _start:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Initialize multi-tab editor state, load optional RO fonts/icons, and probe GFS storage
            addr @a0, code_state
            addr @a1, all_texts
            addr @a2, all_lines
            addr @a3, all_undos
            invoke core.init
            invoke init_assets
            invoke init_storage
            invoke populate_file_tree

            // Load startup.lua from GFS if present; otherwise seed starter buffer
            invoke gfs_load_active
            if r0 == 1 then
                addr @a0, code_state
                addr @a1, str_loaded
                a2 = STR_LOADED_LEN
                invoke core.set_status
            elseif r0 == 0 then
                addr @a0, code_state
                invoke core.seed_default_document
                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.has_storage]
                if t1:32 ~= 0 then
                    addr @a0, code_state
                    addr @a1, str_new_file
                    a2 = STR_NEW_LEN
                    invoke core.set_status
                else
                    addr @a0, code_state
                    addr @a1, str_no_gfs
                    a2 = STR_NO_GFS_LEN
                    invoke core.set_status
                end
            end

            // 2. Create single master Port (0% idle CPU) and bind HANDLE_WINDOW
            a0 = sc.SYS_PORT_CREATE
            movi @a1, proto.HANDLE_SELF_JOB
            a2 = 16
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .exit_now
            end
            addr @t0, rstate
            mem64[t0 + RuntimeState.port_h] = r0

            a1 := r0
            a0 = sc.SYS_PORT_BIND
            movi @a2, proto.HANDLE_WINDOW
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = KEY_WINDOW
            a5 = 0
            invoke usys.u_syscall5

            // 3. Open pure-CSD toplevel Code window (850x550 logical, min 450x400)
            addr @a1, open_req
            a0 = 0
            t0 = 0
            while a0 <u proto.OpenRequest.SIZE do
                mem64[a1 + a0] = t0
                a0 += 8
            end
            t0 = proto.ROLE_WINDOW
            mem32[a1 + proto.OpenRequest.role] = t0:32
            t0 = 6
            mem32[a1 + proto.OpenRequest.corner_radius] = t0:32
            t0 = 850
            mem32[a1 + proto.OpenRequest.width] = t0:32
            t0 = 550
            mem32[a1 + proto.OpenRequest.height] = t0:32
            t0 = 450
            mem32[a1 + proto.OpenRequest.min_width] = t0:32
            t0 = 400
            mem32[a1 + proto.OpenRequest.min_height] = t0:32
            t0 = proto.FLAG_RESIZABLE | proto.FLAG_CLOSABLE | proto.FLAG_MAXIMIZABLE | proto.FLAG_PREMUL_ALPHA | proto.FLAG_ROUNDED_CLIP
            mem32[a1 + proto.OpenRequest.surface_flags] = t0:32
            t0 = 18
            mem32[a1 + proto.OpenRequest.title_len] = t0:32
            t0 = 12
            mem32[a1 + proto.OpenRequest.app_id_len] = t0:32

            addr @a2, str_init_title
            a3 := a1
            a3 += proto.OpenRequest.title
            a0 = 0
            while a0 <u 18 do
                t0 = mem8[a2 + a0]
                mem8[a3 + a0] = t0
                a0 += 1
            end

            addr @a2, str_app_id
            a3 := a1
            a3 += proto.OpenRequest.app_id
            a0 = 0
            while a0 <u 12 do
                t0 = mem8[a2 + a0]
                mem8[a3 + a0] = t0
                a0 += 1
            end

            movi @a0, proto.HANDLE_WINDOW
            invoke window.open

            // 4. Single-Port Blocking Event Loop (0% Idle CPU)
        .wait_loop:
            addr @t0, rstate
            t1:32 = mem32[t0 + RuntimeState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_now
            end

            a0 = sc.SYS_PORT_WAIT
            a1 = mem64[t0 + RuntimeState.port_h]
            addr @a2, port_evs
            a3 = 16
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .wait_loop
            end

        .drain_window:
            movi @a0, proto.HANDLE_WINDOW
            addr @a1, ev_rx_buf
            movi @a2, ipc.CHAN_MAX_MSG_BYTES
            addr @a3, rx_handle
            invoke window.receive_event
            t0 = err.ERR_AGAIN
            if r1 == t0 then
                goto .wait_loop
            end
            if r1 ~= err.OK then
                goto .exit_now
            end
            a1 := r0
            addr @a0, ev_rx_buf
            addr @t0, rx_handle
            a2 = mem64[t0]
            invoke handle_window_event
            addr @t0, rstate
            t1:32 = mem32[t0 + RuntimeState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_now
            end
            goto .drain_window

        .exit_now:
            addr @t0, rstate
            a0 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_h]
            a1 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_va]
            a2 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_bytes]
            invoke rt.free_vmo

            addr @a0, rstate
            invoke rt.retire_old_pool

            addr @t0, rstate
            a0 = mem64[t0 + RuntimeState.custom_font_vmo]
            a1 = mem64[t0 + RuntimeState.custom_font_va]
            a2 = mem64[t0 + RuntimeState.custom_font_mlen]
            invoke rt.free_vmo

            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
        .spin:
            a0 = sc.SYS_THREAD_YIELD
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            goto .spin
        end

    emit usys.text
    emit mem.text
    emit unicode.text
    emit storage.text
    emit blit.text
    emit deflate.text
    emit codec.text
    emit png.text
    emit math.text
    emit color.text
    emit surface.text
    emit effects.text
    emit font.text
    emit vector.text
    emit window.text
    emit rt.text
    emit core.text
end
