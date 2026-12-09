// user/apps/code/code.asm — Standalone Native Hydro Code.app Executable (GEX1, Dual-Arch, 100% PIC, Strict W^X)
// Handles (Spec 14 §5):
//   Slot 0..2: Self Proc / VmSpace / Job
//   Slot 3:    HANDLE_WINDOW (ChannelEnd to porygon.gex)
//   Slot 4:    HANDLE_FONTS  (RO VmObj of fonts.gfnt — supports raw or 8-byte length prefix)
//   Slot 5:    HANDLE_ICONS  (RO VmObj of icons.gvp / core_icons.gvp — supports raw or 8-byte length prefix)
//   Slot 7:    HANDLE_STORAGE_DIR (optional GFS root Dir for browsing, loading & CoW saving files)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/gfx/blit.asm" as blit
import "std/compress/deflate.asm" as deflate
import "std/enc/codec.asm" as codec
import "std/gfx/png.asm" as png
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/lib/gfx/vector.asm" as vector
import "user/lib/rayquaza/protocol.asm" as proto
import "user/lib/rayquaza/client.asm" as window
import "user/apps/code/code_core.asm" as core

if_arch x86
    bits 64
end

export _start

// ============================================================================
// Machine-Checked Dual-Arch Contracts (`sysv_x64` + `aapcs64`)
// ============================================================================

contract free_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract map_asset_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract init_assets
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

contract init_storage
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract scan_dir_to_tree
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract populate_file_tree
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

contract resolve_parent_dir
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract gfs_load_path
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

contract gfs_load_active
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1280
    stack_net 0
end

contract gfs_save_file
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1536
    stack_net 0
end

contract ensure_pool_size
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract flush_frame
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 6144
    stack_net 0
end

contract do_reload
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1536
    stack_net 0
end

contract sync_cursor
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract open_tree_file
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1536
    stack_net 0
end

contract open_path_file
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1536
    stack_net 0
end

contract dispatch_outcome
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 7168
    stack_net 0
end

contract handle_window_event
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 8192
    stack_net 0
end

// ============================================================================
// Constants & Runtime State Layout
// ============================================================================

HANDLE_STORAGE_DIR = (1 << 16) | 7
KEY_WINDOW         = 1
FONT_CACHE_BYTES   = 262144                 // >= font.MIN_CACHE_BYTES (192,512 B)
VEC_SCRATCH_BYTES  = 2097152                // 2 MiB GVEC v1 Retina live preview & icon rasterizer scratch
GVP2_MAGIC_LE      = 0x32505647             // "GVP2"
GFS_CHUNK_BYTES    = devt.GFS_BLOCK_SIZE    // 4096 B per WRITE_EXTENT op

struct RuntimeState, layout=c
    port_h:        u64                      // +0x00  main window event Port
    fs_port_h:     u64                      // +0x08  private 4-slot Port for synchronous GFS CoW commits
    vmo_h:         u64                      // +0x10
    vmo_va:        u64                      // +0x18
    vmo_bytes:     u64                      // +0x20
    slot_stride:   u64                      // +0x28
    old_vmo_h:     u64                      // +0x30
    old_vmo_va:    u64                      // +0x38
    old_vmo_bytes: u64                      // +0x40
    fonts_va:      u64                      // +0x48
    fonts_map_len: u64                      // +0x50
    icons_va:      u64                      // +0x58
    icons_map_len: u64                      // +0x60
    native_w:      u32                      // +0x68
    native_h:      u32                      // +0x6C
    config_serial: u32                      // +0x70
    pool_gen:      u32                      // +0x74
    frame_seq:     u32                      // +0x78
    cur_slot:      u32                      // +0x7C
    has_fonts:     u32                      // +0x80
    has_storage:   u32                      // +0x84
    should_exit:   u32                      // +0x88
    last_cursor:   u32                      // +0x8C
end
assert RuntimeState.SIZE == 0x90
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
    str_root_lbl:     byte "/", 0
    str_apps_dir:     byte "apps", 0
    str_apps_lbl:     byte "/apps", 0
    str_settings_dir: byte "settings", 0
    str_settings_lbl: byte "/settings", 0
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

    emit deflate.rodata
    emit codec.rodata
    emit png.rodata
    emit math.rodata
    emit color.rodata
    emit vector.rodata
    emit core.rodata
end

region bss, write, nobits, align=16
    rt:              reserve u8[RuntimeState.SIZE]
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
    port_evs:        reserve u8[16 * ipc.PortEvent.SIZE]
    damage_rects:    reserve u8[proto.MAX_DAMAGE_RECTS * proto.DamageRect.SIZE]
    clip_buf:        reserve u8[1024]
    dir_entries_buf: reserve u8[32 * devt.DirEntry.SIZE]
    path_scratch:    reserve u8[64]
    fs_stat_buf:     reserve u8[devt.FileStat.SIZE]
    fs_txop_buf:     reserve u8[devt.FsTxOp.SIZE]
    fs_ev_buf:       reserve u8[ipc.PortEvent.SIZE]
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // free_vmo(vmo_h, va, bytes)
    align 4
    free_vmo:
        do
            let vh @ abi.s0, va @ abi.s1, bytes @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                vh := a0
                va := a1
                bytes := a2
                if va ~= 0 then
                    if bytes ~= 0 then
                        a0 = sc.SYS_VM_UNMAP
                        movi @a1, proto.HANDLE_SELF_SPACE
                        a2 := va
                        a3 := bytes
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
                if vh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // map_asset_vmo(handle, expected_magic, size_field_off) -> (ret0=payload_ptr, ret1=payload_len)
    align 4
    map_asset_vmo:
        do
            let hnd @ abi.s0, magic @ abi.s1, sz_off @ abi.s2, va0 @ abi.s3, hdr_off @ abi.s4, pay_len @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                hnd := a0
                magic:32 := a1:32
                sz_off := a2
                va0 = 0
                hdr_off = 0
                pay_len = 0

                a0 = sc.SYS_HANDLE_INSPECT
                a1 := hnd
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                r0 &= 0xFFFF
                if r0 ~= typ.OBJ_VMOBJ then
                    goto .fail
                end

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := hnd
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                va0 := r0

                t0:32 = mem32[va0]
                if t0:32 == magic:32 then
                    hdr_off = 0
                else
                    t0:32 = mem32[va0 + 8]
                    if t0:32 == magic:32 then
                        hdr_off = 8
                    else
                        goto .unmap_fail
                    end
                end

                t0 := va0
                t0 += hdr_off
                t0 += sz_off
                pay_len:32 = mem32[t0]
                if pay_len <u 32 then
                    goto .unmap_fail
                end
                movi @t1, 67108864
                if pay_len >u t1 then
                    goto .unmap_fail
                end

                a0 = sc.SYS_VM_UNMAP
                movi @a1, proto.HANDLE_SELF_SPACE
                a2 := va0
                movi @a3, typ.PAGE_SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                va0 = 0

                t0 := hdr_off
                t0 += pay_len
                t0 += 4095
                movi @t1, typ.PAGE_MASK
                t0 &= t1

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := hnd
                a3 = 0
                a4 := t0
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end

                r0 += hdr_off
                r1 := pay_len
                goto .done

            .unmap_fail:
                if va0 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, proto.HANDLE_SELF_SPACE
                    a2 := va0
                    movi @a3, typ.PAGE_SIZE
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .fail:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // init_assets() — maps optional Slot 4 (fonts.gfnt) and Slot 5 (icons.gvp)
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
                movi @a1, font.GFNT_MAGIC_LE
                a2 = 8
                invoke map_asset_vmo
                if r0 ~= 0 then
                    addr @t0, rt
                    mem64[t0 + RuntimeState.fonts_va] = r0
                    mem64[t0 + RuntimeState.fonts_map_len] = r1
                    a2 := r1
                    a1 := r0
                    addr @a0, font_svc
                    addr @a3, font_cache
                    movi @a4, FONT_CACHE_BYTES
                    invoke font.init
                    if r0 == font.OK then
                        addr @t0, rt
                        t1 = 1
                        mem32[t0 + RuntimeState.has_fonts] = t1:32
                        addr @t0, render_res
                        addr @t1, font_svc
                        mem64[t0 + core.RenderResources.fonts] = t1
                    end
                end

                movi @a0, proto.HANDLE_ICONS
                movi @a1, GVP2_MAGIC_LE
                a2 = 24
                invoke map_asset_vmo
                if r0 ~= 0 then
                    addr @t0, rt
                    mem64[t0 + RuntimeState.icons_va] = r0
                    mem64[t0 + RuntimeState.icons_map_len] = r1
                    addr @t0, render_res
                    mem64[t0 + core.RenderResources.icons_pack] = r0
                    mem64[t0 + core.RenderResources.icons_len] = r1
                end
            end
            ret
        end

    // init_storage() — probes optional Slot 7 (HANDLE_STORAGE_DIR) and creates private fs_port_h
    align 4
    init_storage:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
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
                if r0 ~= typ.OBJ_DIR then
                    goto .done
                end

                a0 = sc.SYS_PORT_CREATE
                movi @a1, proto.HANDLE_SELF_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                addr @t0, rt
                mem64[t0 + RuntimeState.fs_port_h] = r0
                t1 = 1
                mem32[t0 + RuntimeState.has_storage] = t1:32
            .done:
            end
            ret
        end

    // scan_dir_to_tree(dir_h, prefix_ptr, prefix_len) — appends all files in dir_h to sidebar tree
    align 4
    scan_dir_to_tree:
        do
            let dir_h @ abi.s0, pfx_p @ abi.s1, pfx_l @ abi.s2, cnt @ abi.s3, idx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                dir_h := a0
                pfx_p := a1
                pfx_l := a2

                a0 = sc.SYS_DIR_LIST
                a1 := dir_h
                addr @a2, dir_entries_buf
                movi @a3, 32 * devt.DirEntry.SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                cnt := r0
                if cnt >u 32 then
                    cnt = 32
                end

                idx = 0
                while idx <u cnt do
                    t0 := idx
                    t0 <<= 6
                    addr @t1, dir_entries_buf
                    t0 += t1
                    t1 = mem16[t0 + devt.DirEntry.kind]
                    if t1 == devt.GFS_INO_FILE then
                        a3 = mem8[t0 + devt.DirEntry.name_len]
                        if a3 ~= 0 then
                            // Build full relative path into path_scratch: [prefix/]name
                            addr @a4, path_scratch
                            a5 = 0
                            if pfx_l ~= 0 then
                                a1 = 0
                                while a1 <u pfx_l do
                                    t1 = mem8[pfx_p + a1]
                                    mem8[a4 + a5] = t1
                                    a1 += 1
                                    a5 += 1
                                end
                                t1 = '/'
                                mem8[a4 + a5] = t1
                                a5 += 1
                            end
                            a2 := t0
                            a2 += devt.DirEntry.name
                            a1 = 0
                            while a1 <u a3 do
                                if a5 >=u 63 then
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
                    idx += 1
                end
            .done:
            end
            ret
        end

    // populate_file_tree() — populates sidebar with /, /settings, and /apps from Slot 7 GFS (or demo tree if diskless)
    align 4
    populate_file_tree:
        do
            let sub_h @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.has_storage]
                if t1:32 == 0 then
                    addr @a0, code_state
                    invoke core.seed_demo_tree
                    goto .done
                end

                addr @a0, code_state
                invoke core.tree_clear

                // 1. Root `/`
                addr @a0, code_state
                movi @a1, (1 << 8) | 0
                addr @a2, str_root_lbl
                a3 = 1
                addr @a4, str_root_lbl
                a5 = 0
                invoke core.tree_add_item

                movi @a0, HANDLE_STORAGE_DIR
                a1 = 0
                a2 = 0
                invoke scan_dir_to_tree

                // 2. `/settings`
                a0 = sc.SYS_DIR_OPEN
                movi @a1, HANDLE_STORAGE_DIR
                addr @a2, str_settings_dir
                a3 = 8
                movi @a4, typ.RIGHT_READ | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    sub_h := r0
                    addr @a0, code_state
                    movi @a1, (1 << 8) | 0
                    addr @a2, str_settings_lbl
                    a3 = 9
                    addr @a4, str_settings_dir
                    a5 = 8
                    invoke core.tree_add_item

                    a0 := sub_h
                    addr @a1, str_settings_dir
                    a2 = 8
                    invoke scan_dir_to_tree

                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := sub_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                // 3. `/apps`
                a0 = sc.SYS_DIR_OPEN
                movi @a1, HANDLE_STORAGE_DIR
                addr @a2, str_apps_dir
                a3 = 4
                movi @a4, typ.RIGHT_READ | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    sub_h := r0
                    addr @a0, code_state
                    movi @a1, (1 << 8) | 0
                    addr @a2, str_apps_lbl
                    a3 = 5
                    addr @a4, str_apps_dir
                    a5 = 4
                    invoke core.tree_add_item

                    a0 := sub_h
                    addr @a1, str_apps_dir
                    a2 = 4
                    invoke scan_dir_to_tree

                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := sub_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .done:
            end
            ret
        end

    // resolve_parent_dir(path_ptr, path_len, for_write) -> (ret0=dir_h or 0, ret1=base_off)
    // Strips leading '/', iteratively walks ALL parent path components (closing intermediate handles),
    // and returns (parent_dir_h, leaf_offset). Rejects empty leaf (returns 0, 0).
    align 4
    resolve_parent_dir:
        do
            let pp @ abi.s0, pl @ abi.s1, fw @ abi.s2, cur_dir @ abi.s3, pos @ abi.s4, scan @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                pp := a0
                pl := a1
                fw := a2
                movi @cur_dir, HANDLE_STORAGE_DIR
                pos = 0

                // Strip leading '/' characters
                while pos <u pl do
                    t0 = mem8[pp + pos]
                    if t0 ~= '/' then
                        break
                    end
                    pos += 1
                end

            .walk_comp:
                if pos >=u pl then
                    goto .fail_close
                end

                // Find next '/' from pos..pl
                scan := pos
                while scan <u pl do
                    t0 = mem8[pp + scan]
                    if t0 == '/' then
                        break
                    end
                    scan += 1
                end

                // No more '/' -> remaining slice [pos..pl) is the leaf filename!
                if scan >=u pl then
                    r0 := cur_dir
                    r1 := pos
                    goto .done
                end

                // Component is [pos..scan); open subdirectory from cur_dir
                a0 = sc.SYS_DIR_OPEN
                a1 := cur_dir
                a2 := pp
                a2 += pos
                a3 := scan
                a3 -= pos
                if fw ~= 0 then
                    movi @a4, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT | typ.RIGHT_FLUSH
                else
                    movi @a4, typ.RIGHT_READ | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT
                end
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail_close
                end

                // Close previous intermediate dir handle (never close HANDLE_STORAGE_DIR)
                t0 := r0
                movi @t1, HANDLE_STORAGE_DIR
                if cur_dir ~= t1 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := cur_dir
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    cur_dir := t0
                    invoke usys.u_syscall5
                else
                    cur_dir := t0
                end

                // Advance past '/' and any redundant consecutive '/'
                pos := scan
                pos += 1
                while pos <u pl do
                    t0 = mem8[pp + pos]
                    if t0 ~= '/' then
                        break
                    end
                    pos += 1
                end
                goto .walk_comp

            .fail_close:
                movi @t1, HANDLE_STORAGE_DIR
                if cur_dir ~= t1 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := cur_dir
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // gfs_load_path(path_ptr, path_len, open_new_tab) -> ret0 = 0 fail, 1 loaded, 2 loaded read-only (>32 KiB)
    align 4
    gfs_load_path:
        do
            let pp @ abi.s0, pl @ abi.s1, new_t @ abi.s2, dir_h @ abi.s3, fh @ abi.s4, vmo_h @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(map_va: u64, map_len: u64, fsize: u64, loaded_ok: u64, boff: u64, is_trunc: u64), align 16
                pp := a0
                pl := a1
                new_t := a2
                dir_h = 0
                fh = 0
                vmo_h = 0
                t0 = 0
                mem64[stack + frame.map_va] = t0
                mem64[stack + frame.map_len] = t0
                mem64[stack + frame.fsize] = t0
                mem64[stack + frame.loaded_ok] = t0
                mem64[stack + frame.boff] = t0
                mem64[stack + frame.is_trunc] = t0

                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.has_storage]
                if t1:32 == 0 then
                    goto .cleanup
                end
                if pl == 0 then
                    goto .cleanup
                end

                a0 := pp
                a1 := pl
                a2 = 0
                invoke resolve_parent_dir
                if r0 == 0 then
                    goto .cleanup
                end
                dir_h := r0
                mem64[stack + frame.boff] = r1

                t0 = mem64[stack + frame.boff]
                a0 = sc.SYS_FILE_OPEN
                a1 := dir_h
                a2 := pp
                a2 += t0
                a3 := pl
                a3 -= t0
                a4 = typ.RIGHT_READ | typ.RIGHT_INSPECT
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                fh := r0

                a0 = sc.SYS_FILE_STAT
                a1 := fh
                addr @a2, fs_stat_buf
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                addr @t0, fs_stat_buf
                t1 = mem64[t0 + devt.FileStat.size_bytes]
                movi @t0, core.TEXT_CAP - 1
                if t1 >u t0 then
                    t1 := t0
                    a0 = 1
                    mem64[stack + frame.is_trunc] = a0
                end
                mem64[stack + frame.fsize] = t1

                if t1 == 0 then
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

                a0 = sc.SYS_FILE_AS_VMO
                a1 := fh
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                vmo_h := r0

                t1 = mem64[stack + frame.fsize]
                t1 += 4095
                movi @t0, typ.PAGE_MASK
                t1 &= t0
                mem64[stack + frame.map_len] = t1

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := vmo_h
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
                    a4 = mem64[stack + frame.fsize]
                    invoke core.open_or_focus_tab
                else
                    a1 := r0
                    addr @a0, code_state
                    a2 = mem64[stack + frame.fsize]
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
                a2 = mem64[stack + frame.map_va]
                if a2 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, proto.HANDLE_SELF_SPACE
                    a3 = mem64[stack + frame.map_len]
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if vmo_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if fh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := fh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if dir_h ~= 0 then
                    movi @t0, HANDLE_STORAGE_DIR
                    if dir_h ~= t0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := dir_h
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
                r0 = mem64[stack + frame.loaded_ok]
            end
            ret
        end

    // gfs_load_active() -> ret0 = 1 if loaded active tab path from GFS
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
    // Atomically commits active tab's text_buf to GFS via CoW transaction!
    align 4
    gfs_save_file:
        do
            let dir_h @ abi.s0, tx_id @ abi.s1, off @ abi.s2, dlen @ abi.s3, chunk @ abi.s4, ok @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(bptr: u64, blen: u64, tptr: u64, save_err: u64, close_win: u64, plen32: u32, tlen32: u32), align 16
                dir_h = 0
                tx_id = 0
                ok = 0
                t0 = 0
                mem64[stack + frame.save_err] = t0
                mem64[stack + frame.close_win] = t0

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

                addr @t0, rt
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
                mem64[stack + frame.bptr] = r0
                a0 := r0
                a1:32 = mem32[stack + frame.plen32]
                a2 = 1
                invoke resolve_parent_dir
                if r0 == 0 then
                    goto .fail
                end
                dir_h := r0
                t0 = mem64[stack + frame.bptr]
                t0 += r1
                mem64[stack + frame.bptr] = t0
                t1:32 = mem32[stack + frame.plen32]
                t1 -= r1
                mem64[stack + frame.blen] = t1

                addr @a0, code_state
                addr_stack @a1, frame.tlen32
                invoke core.get_active_text
                mem64[stack + frame.tptr] = r0
                dlen:32 = mem32[stack + frame.tlen32]

                // 1. Begin GFS CoW transaction on parent dir handle
                a0 = sc.SYS_FS_TX_BEGIN
                a1 := dir_h
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.save_err] = r1
                    goto .fail
                end
                tx_id := r0

                // 2. Stage CREATE_FILE (ignore ERR_EXISTS when overwriting)
                addr @t0, fs_txop_buf
                a0 = 0
                t1 = 0
                while a0 <u devt.FsTxOp.SIZE do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                t1 = devt.FS_TX_OP_CREATE_FILE
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                a2 = mem64[stack + frame.bptr]
                mem64[t0 + devt.FsTxOp.path_ptr] = a2
                a2 = mem64[stack + frame.blen]
                mem32[t0 + devt.FsTxOp.path_len] = a2:32

                a0 = sc.SYS_FS_TX_STAGE
                a1 := dir_h
                a2 := tx_id
                addr @a3, fs_txop_buf
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    t0 = err.ERR_EXISTS
                    if r1 ~= t0 then
                        mem64[stack + frame.save_err] = r1
                        goto .abort_tx
                    end
                end

                // 3. Stage chunked WRITE_EXTENT (<= 4096 B per op)
                off = 0
            .wr_chunk:
                chunk := dlen
                chunk -= off
                movi @t0, GFS_CHUNK_BYTES
                if chunk >u t0 then
                    chunk := t0
                end

                addr @t0, fs_txop_buf
                a0 = 0
                t1 = 0
                while a0 <u devt.FsTxOp.SIZE do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                t1 = devt.FS_TX_OP_WRITE_EXTENT
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                a2 = mem64[stack + frame.bptr]
                mem64[t0 + devt.FsTxOp.path_ptr] = a2
                a2 = mem64[stack + frame.blen]
                mem32[t0 + devt.FsTxOp.path_len] = a2:32
                a2 = mem64[stack + frame.tptr]
                a2 += off
                mem64[t0 + devt.FsTxOp.data_ptr] = a2
                mem32[t0 + devt.FsTxOp.data_len] = chunk:32
                mem32[t0 + devt.FsTxOp.file_off] = off:32

                a0 = sc.SYS_FS_TX_STAGE
                a1 := dir_h
                a2 := tx_id
                addr @a3, fs_txop_buf
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.save_err] = r1
                    goto .abort_tx
                end

                off += chunk
                if off <u dlen then
                    goto .wr_chunk
                end

                // 4. Commit on private fs_port_h & wait for terminal completion event
                a0 = sc.SYS_FS_TX_COMMIT
                a1 := dir_h
                a2 := tx_id
                addr @t0, rt
                a3 = mem64[t0 + RuntimeState.fs_port_h]
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.save_err] = r1
                    goto .abort_tx
                end
                tx_id = 0

                a0 = sc.SYS_PORT_WAIT
                addr @t0, rt
                a1 = mem64[t0 + RuntimeState.fs_port_h]
                addr @a2, fs_ev_buf
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.save_err] = r1
                    goto .fail
                end

                addr @t0, fs_ev_buf
                t1:32 = mem32[t0 + ipc.PortEvent.status]
                // Sign-extend i32 status to compare against negative err codes
                t1 <<= 32
                t1 >>>= 32
                if t1 ~= err.OK then
                    mem64[stack + frame.save_err] = t1
                    goto .fail
                end

                ok = 1
                addr @a0, code_state
                invoke core.mark_saved
                mem64[stack + frame.close_win] = r0
                invoke populate_file_tree
                goto .done

            .abort_tx:
                if tx_id ~= 0 then
                    a0 = sc.SYS_FS_TX_ABORT
                    a1 := dir_h
                    a2 := tx_id
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .fail:
                if ok == 0 then
                    addr @a0, code_state
                    invoke core.clear_close_after_save
                    t0 = mem64[stack + frame.save_err]
                    t1 = err.ERR_ACCESS
                    if t0 == t1 then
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
                end
            .done:
                if dir_h ~= 0 then
                    movi @t0, HANDLE_STORAGE_DIR
                    if dir_h ~= t0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := dir_h
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
                r0 = mem64[stack + frame.close_win]
            end
            ret
        end

    // ensure_pool_size(native_w, native_h) -> ret0 = 1 ok, 0 fail
    align 4
    ensure_pool_size:
        do
            let nw @ abi.s0, nh @ abi.s1, sstride @ abi.s2, total_b @ abi.s3, new_vmo @ abi.s4, new_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(areq: u8[proto.AttachBuffersRequest.SIZE]), align 16
                nw:32 := a0:32
                nh:32 := a1:32
                if nw == 0 then
                    nw = 64
                end
                if nh == 0 then
                    nh = 64
                end

                addr @t0, rt
                t1 = mem64[t0 + RuntimeState.vmo_va]
                if t1 ~= 0 then
                    a0:32 = mem32[t0 + RuntimeState.native_w]
                    a1:32 = mem32[t0 + RuntimeState.native_h]
                    if a0:32 == nw:32 then
                        if a1:32 == nh:32 then
                            r0 = 1
                            goto .done
                        end
                    end
                end

                sstride := nw
                sstride <<= 2
                sstride *= nh
                sstride += 4095
                movi @t0, typ.PAGE_MASK
                sstride &= t0
                total_b := sstride
                total_b <<= 1

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, proto.HANDLE_SELF_JOB
                a2 := total_b
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                new_vmo := r0

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := new_vmo
                a3 = 0
                a4 := total_b
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 := new_vmo
                    a1 = 0
                    a2 = 0
                    invoke free_vmo
                    r0 = 0
                    goto .done
                end
                new_va := r0

                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.pool_gen]
                t1 += 1
                mem32[t0 + RuntimeState.pool_gen] = t1:32

                addr_stack @a2, frame.areq
                a0 = 0
                mem64[a2 + 0] = a0
                mem64[a2 + 8] = a0
                mem32[a2 + proto.AttachBuffersRequest.width] = nw:32
                mem32[a2 + proto.AttachBuffersRequest.height] = nh:32
                a0 := nw
                a0 <<= 2
                mem32[a2 + proto.AttachBuffersRequest.stride_bytes] = a0:32
                a0 = 2
                mem32[a2 + proto.AttachBuffersRequest.buffer_count] = a0:32
                mem64[a2 + proto.AttachBuffersRequest.slot_stride] = sstride
                a0 = proto.PIXEL_ARGB8888_PREMUL
                mem32[a2 + proto.AttachBuffersRequest.pixel_format] = a0:32
                mem32[a2 + proto.AttachBuffersRequest.pool_generation] = t1:32

                movi @a0, proto.HANDLE_WINDOW
                a1 := new_vmo
                invoke window.attach_buffers
                if r0 ~= err.OK then
                    a0 := new_vmo
                    a1 := new_va
                    a2 := total_b
                    invoke free_vmo
                    r0 = 0
                    goto .done
                end

                addr @t0, rt
                a0 = mem64[t0 + RuntimeState.old_vmo_h]
                a1 = mem64[t0 + RuntimeState.old_vmo_va]
                a2 = mem64[t0 + RuntimeState.old_vmo_bytes]
                if a0 ~= 0 then
                    invoke free_vmo
                    addr @t0, rt
                end
                t1 = mem64[t0 + RuntimeState.vmo_h]
                mem64[t0 + RuntimeState.old_vmo_h] = t1
                t1 = mem64[t0 + RuntimeState.vmo_va]
                mem64[t0 + RuntimeState.old_vmo_va] = t1
                t1 = mem64[t0 + RuntimeState.vmo_bytes]
                mem64[t0 + RuntimeState.old_vmo_bytes] = t1

                mem64[t0 + RuntimeState.vmo_h] = new_vmo
                mem64[t0 + RuntimeState.vmo_va] = new_va
                mem64[t0 + RuntimeState.vmo_bytes] = total_b
                mem64[t0 + RuntimeState.slot_stride] = sstride
                mem32[t0 + RuntimeState.native_w] = nw:32
                mem32[t0 + RuntimeState.native_h] = nh:32
                t1 = 0
                mem32[t0 + RuntimeState.cur_slot] = t1:32
                r0 = 1
            .done:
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

            addr @t0, rt
            t1 = mem64[t0 + RuntimeState.vmo_va]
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
                addr @t0, rt
                slot_i:32 = mem32[t0 + RuntimeState.cur_slot]
                if r0 ~= 0 then
                    slot_i ^= 1
                    mem32[t0 + RuntimeState.cur_slot] = slot_i:32
                end

                a1 = mem64[t0 + RuntimeState.vmo_va]
                if slot_i ~= 0 then
                    t1 = mem64[t0 + RuntimeState.slot_stride]
                    a1 += t1
                end
                a2:32 = mem32[t0 + RuntimeState.native_w]
                a3:32 = mem32[t0 + RuntimeState.native_h]
                a4 := a2
                addr_stack @a0, frame.surf
                invoke blit.blit_surface_init

                addr @a0, code_state
                addr_stack @a1, frame.surf
                addr @a2, render_res
                addr @a3, damage_rects
                invoke core.render_frame
                r0 <<= 32
                r0 >>>= 32
                if r0 <s 0 then
                    goto .done
                end
                dmg_cnt := r0

                addr @t0, rt
                a2:32 = mem32[t0 + RuntimeState.frame_seq]
                a2 += 1
                mem32[t0 + RuntimeState.frame_seq] = a2:32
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

                addr @t0, rt
                a0 = mem64[t0 + RuntimeState.old_vmo_h]
                if a0 ~= 0 then
                    a1 = mem64[t0 + RuntimeState.old_vmo_va]
                    a2 = mem64[t0 + RuntimeState.old_vmo_bytes]
                    t1 = 0
                    mem64[t0 + RuntimeState.old_vmo_h] = t1
                    mem64[t0 + RuntimeState.old_vmo_va] = t1
                    mem64[t0 + RuntimeState.old_vmo_bytes] = t1
                    invoke free_vmo
                end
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
                addr @t0, rt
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

    // sync_cursor() — reports cursor shape changes to Porygon via window.set_cursor
    align 4
    sync_cursor:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @a0, code_state
                invoke core.desired_cursor
                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.last_cursor]
                if r0:32 ~= t1:32 then
                    mem32[t0 + RuntimeState.last_cursor] = r0:32
                    a1 := r0
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.set_cursor
                end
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
                addr @t0, rt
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
                addr @t0, rt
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
                    addr @t0, rt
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
                        addr @t0, rt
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

    // handle_window_event(buf_ptr, blen)
    align 4
    handle_window_event:
        do
            let bufp @ abi.s0, blen @ abi.s1, kind @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a1 <u proto.Header.SIZE then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(out: u8[core.Outcome.SIZE]), align 16
                bufp := a0
                blen := a1
                kind = mem16[bufp + proto.Header.kind]

                if kind == proto.EVENT_CONFIGURED then
                    if blen <u proto.ConfigureEvent.SIZE then
                        goto .done
                    end
                    addr @t0, rt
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

                    a0:32 = mem32[bufp + proto.ConfigureEvent.native_width]
                    a1:32 = mem32[bufp + proto.ConfigureEvent.native_height]
                    invoke ensure_pool_size
                    if r0 ~= 0 then
                        invoke flush_frame
                    end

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

                elseif kind == proto.EVENT_CLOSE_REQUESTED then
                    addr @a0, code_state
                    invoke core.on_close_requested
                    if r0 ~= 0 then
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.close
                        addr @t0, rt
                        t1 = 1
                        mem32[t0 + RuntimeState.should_exit] = t1:32
                    else
                        invoke flush_frame
                    end
                end
            .done:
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
                addr @t0, rt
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
            addr @t0, rt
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
            addr @t0, rt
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
            a3 = 0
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
            invoke handle_window_event
            addr @t0, rt
            t1:32 = mem32[t0 + RuntimeState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_now
            end
            goto .drain_window

        .exit_now:
            addr @t0, rt
            a0 = mem64[t0 + RuntimeState.vmo_h]
            a1 = mem64[t0 + RuntimeState.vmo_va]
            a2 = mem64[t0 + RuntimeState.vmo_bytes]
            invoke free_vmo

            addr @t0, rt
            a0 = mem64[t0 + RuntimeState.old_vmo_h]
            a1 = mem64[t0 + RuntimeState.old_vmo_va]
            a2 = mem64[t0 + RuntimeState.old_vmo_bytes]
            invoke free_vmo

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
    emit core.text
end
