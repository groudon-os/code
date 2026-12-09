// user/apps/code/code.asm — Standalone Native Hydro Code.app Executable (GEX1, Dual-Arch, 100% PIC, Strict W^X)
// Handles (Spec 14 §5):
//   Slot 0..2: Self Proc / VmSpace / Job
//   Slot 3:    HANDLE_WINDOW (ChannelEnd to porygon.gex)
//   Slot 4:    HANDLE_FONTS  (RO VmObj of fonts.gfnt — supports raw or 8-byte length prefix)
//   Slot 5:    HANDLE_ICONS  (RO VmObj of icons.gvp / core_icons.gvp — supports raw or 8-byte length prefix)
//   Slot 7:    HANDLE_STORAGE_DIR (optional GFS root Dir for loading/saving startup.lua via CoW transactions)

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
// Constants & Runtime State Layout
// ============================================================================

HANDLE_STORAGE_DIR = (1 << 16) | 7
KEY_WINDOW         = 1
FONT_CACHE_BYTES   = 262144                 // >= font.MIN_CACHE_BYTES (192,512 B)
VEC_SCRATCH_BYTES  = 131072                 // 128 KiB GVEC icon rasterizer scratch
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
    _pad0:         u32                      // +0x8C
end
assert RuntimeState.SIZE == 0x90
assert RuntimeState.ALIGN == 8

// ============================================================================
// Read-Only Data & BSS
// ============================================================================

STR_LOADED_LEN   = 18
STR_NEW_LEN      = 24
STR_NO_GFS_LEN   = 26
STR_SAVE_ERR_LEN = 11

region rodata, alloc, align=8
    str_init_title:  byte "Code - startup.lua", 0
    str_app_id:      byte "groudon.code", 0
    str_loaded:      byte "Loaded startup.lua"
    assert $ - str_loaded == STR_LOADED_LEN
    byte 0
    str_new_file:    byte "New file (not saved yet)"
    assert $ - str_new_file == STR_NEW_LEN
    byte 0
    str_no_gfs:      byte "No storage folder attached"
    assert $ - str_no_gfs == STR_NO_GFS_LEN
    byte 0
    str_save_err:    byte "Save failed"
    assert $ - str_save_err == STR_SAVE_ERR_LEN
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
    rt:             reserve u8[RuntimeState.SIZE]
    render_res:     reserve u8[core.RenderResources.SIZE]
    code_state:     reserve u8[core.State.SIZE]
    text_buf:       reserve u8[core.TEXT_CAP]
    line_starts:    reserve u32[core.MAX_LINES]
    font_svc:       reserve u8[font.Service.SIZE]
    font_cache:     reserve u8[FONT_CACHE_BYTES]
    vec_scratch:    reserve u8[VEC_SCRATCH_BYTES]
    open_req:       reserve u8[proto.OpenRequest.SIZE]
    ev_rx_buf:      reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    port_evs:       reserve u8[16 * ipc.PortEvent.SIZE]
    damage_rects:   reserve u8[proto.MAX_DAMAGE_RECTS * proto.DamageRect.SIZE]
    fs_stat_buf:    reserve u8[devt.FileStat.SIZE]
    fs_txop_buf:    reserve u8[devt.FsTxOp.SIZE]
    fs_ev_buf:      reserve u8[ipc.PortEvent.SIZE]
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

    // gfs_load_file() -> ret0 = 1 if loaded from GFS, 0 otherwise
    // Reads code_state.filename from HANDLE_STORAGE_DIR via SYS_FILE_OPEN + SYS_FILE_AS_VMO.
    align 4
    gfs_load_file:
        do
            let fh @ abi.s0, vmo_h @ abi.s1, map_va @ abi.s2, map_len @ abi.s3, fsize @ abi.s4, ok @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                fh = 0
                vmo_h = 0
                map_va = 0
                map_len = 0
                fsize = 0
                ok = 0

                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.has_storage]
                if t1:32 == 0 then
                    goto .cleanup
                end

                addr @t0, code_state
                a0 = sc.SYS_FILE_OPEN
                movi @a1, HANDLE_STORAGE_DIR
                a2 := t0
                a2 += core.State.filename
                a3:32 = mem32[t0 + core.State.filename_len]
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
                fsize = mem64[t0 + devt.FileStat.size_bytes]
                movi @t0, core.TEXT_CAP - 1
                if fsize >u t0 then
                    fsize := t0
                end

                if fsize == 0 then
                    addr @a0, code_state
                    a1 = 0
                    a2 = 0
                    invoke core.load_document
                    ok = 1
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

                map_len := fsize
                map_len += 4095
                movi @t0, typ.PAGE_MASK
                map_len &= t0

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := vmo_h
                a3 = 0
                a4 := map_len
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .cleanup
                end
                map_va := r0

                addr @a0, code_state
                a1 := map_va
                a2 := fsize
                invoke core.load_document
                ok = 1

            .cleanup:
                if map_va ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, proto.HANDLE_SELF_SPACE
                    a2 := map_va
                    a3 := map_len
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
                r0 := ok
            end
            ret
        end

    // gfs_save_file() — atomically commits text_buf[0..text_len) to GFS via CoW transaction!
    align 4
    gfs_save_file:
        do
            let tx_id @ abi.s0, off @ abi.s1, dlen @ abi.s2, chunk @ abi.s3, ok @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                tx_id = 0
                ok = 0

                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.has_storage]
                if t1:32 == 0 then
                    addr @a0, code_state
                    addr @a1, str_no_gfs
                    a2 = STR_NO_GFS_LEN
                    invoke core.set_status
                    goto .done
                end

                addr @t0, code_state
                dlen:32 = mem32[t0 + core.State.text_len]

                // 1. Begin GFS CoW transaction on HANDLE_STORAGE_DIR
                a0 = sc.SYS_FS_TX_BEGIN
                movi @a1, HANDLE_STORAGE_DIR
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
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
                addr @a1, code_state
                a2 := a1
                a2 += core.State.filename
                mem64[t0 + devt.FsTxOp.path_ptr] = a2
                a2:32 = mem32[a1 + core.State.filename_len]
                mem32[t0 + devt.FsTxOp.path_len] = a2:32

                a0 = sc.SYS_FS_TX_STAGE
                movi @a1, HANDLE_STORAGE_DIR
                a2 := tx_id
                addr @a3, fs_txop_buf
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    t0 = err.ERR_EXISTS
                    if r1 ~= t0 then
                        goto .abort_tx
                    end
                end

                // 3. Stage chunked WRITE_EXTENT (<= 4096 B per op; supports 0-byte empty file too)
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
                addr @a1, code_state
                a2 := a1
                a2 += core.State.filename
                mem64[t0 + devt.FsTxOp.path_ptr] = a2
                a2:32 = mem32[a1 + core.State.filename_len]
                mem32[t0 + devt.FsTxOp.path_len] = a2:32
                addr @a2, text_buf
                a2 += off
                mem64[t0 + devt.FsTxOp.data_ptr] = a2
                mem32[t0 + devt.FsTxOp.data_len] = chunk:32
                mem32[t0 + devt.FsTxOp.file_off] = off:32

                a0 = sc.SYS_FS_TX_STAGE
                movi @a1, HANDLE_STORAGE_DIR
                a2 := tx_id
                addr @a3, fs_txop_buf
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .abort_tx
                end

                off += chunk
                if off <u dlen then
                    goto .wr_chunk
                end

                // 4. Commit on private fs_port_h & wait for terminal completion event
                a0 = sc.SYS_FS_TX_COMMIT
                movi @a1, HANDLE_STORAGE_DIR
                a2 := tx_id
                addr @t0, rt
                a3 = mem64[t0 + RuntimeState.fs_port_h]
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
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
                    goto .fail
                end

                addr @t0, fs_ev_buf
                t1:32 = mem32[t0 + ipc.PortEvent.status]
                if t1:32 ~= err.OK then
                    goto .fail
                end

                ok = 1
                addr @a0, code_state
                invoke core.mark_saved
                goto .done

            .abort_tx:
                if tx_id ~= 0 then
                    a0 = sc.SYS_FS_TX_ABORT
                    movi @a1, HANDLE_STORAGE_DIR
                    a2 := tx_id
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .fail:
                if ok == 0 then
                    addr @a0, code_state
                    addr @a1, str_save_err
                    a2 = STR_SAVE_ERR_LEN
                    invoke core.set_status
                end
            .done:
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
                    a1 := t0
                    a1 += core.State.title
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

    // do_reload() — reloads startup.lua from GFS (or reports status if unavailable)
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
                invoke gfs_load_file
                if r0 ~= 0 then
                    addr @a0, code_state
                    addr @a1, str_loaded
                    a2 = STR_LOADED_LEN
                    invoke core.set_status
                else
                    addr @a0, code_state
                    addr @a1, str_new_file
                    a2 = STR_NEW_LEN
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
            let act @ abi.s0, aux_v @ abi.s1, pser @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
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
                    invoke flush_frame
                elseif act:32 == core.ACTION_RELOAD then
                    invoke do_reload
                    invoke flush_frame
                elseif act:32 == core.ACTION_REPAINT then
                    invoke flush_frame
                end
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

                elseif kind == proto.EVENT_CLOSE_REQUESTED then
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.close
                    addr @t0, rt
                    t1 = 1
                    mem32[t0 + RuntimeState.should_exit] = t1:32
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

            // 1. Initialize editor state, load optional RO fonts/icons, and probe GFS storage
            addr @a0, code_state
            addr @a1, text_buf
            addr @a2, line_starts
            invoke core.init
            invoke init_assets
            invoke init_storage

            // Load startup.lua from GFS if present; otherwise seed starter buffer
            invoke gfs_load_file
            if r0 ~= 0 then
                addr @a0, code_state
                addr @a1, str_loaded
                a2 = STR_LOADED_LEN
                invoke core.set_status
            else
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

            // 3. Open pure-CSD toplevel Code window (780x540 logical)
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
            t0 = 780
            mem32[a1 + proto.OpenRequest.width] = t0:32
            t0 = 540
            mem32[a1 + proto.OpenRequest.height] = t0:32
            t0 = 360
            mem32[a1 + proto.OpenRequest.min_width] = t0:32
            t0 = 240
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
