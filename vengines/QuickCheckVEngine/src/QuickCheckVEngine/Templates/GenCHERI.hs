--
-- SPDX-License-Identifier: BSD-2-Clause
--
-- Copyright (c) 2019-2020 Peter Rugg
-- Copyright (c) 2020 Alexandre Joannou
-- All rights reserved.
--
-- This software was developed by SRI International and the University of
-- Cambridge Computer Laboratory (Department of Computer Science and
-- Technology) under DARPA contract HR0011-18-C-0016 ("ECATS"), as part of the
-- DARPA SSITH research programme.
--
-- Redistribution and use in source and binary forms, with or without
-- modification, are permitted provided that the following conditions
-- are met:
-- 1. Redistributions of source code must retain the above copyright
--    notice, this list of conditions and the following disclaimer.
-- 2. Redistributions in binary form must reproduce the above copyright
--    notice, this list of conditions and the following disclaimer in the
--    documentation and/or other materials provided with the distribution.
--
-- THIS SOFTWARE IS PROVIDED BY THE AUTHOR AND CONTRIBUTORS ``AS IS'' AND
-- ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
-- IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
-- ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR OR CONTRIBUTORS BE LIABLE
-- FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
-- DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
-- OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
-- HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
-- LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
-- OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
-- SUCH DAMAGE.
--

module QuickCheckVEngine.Templates.GenCHERI (
  capDecodeTest,
  cLoadTagsTest,
  -- gen_simple_cclear, -- CHERIoT lacks cclear instr
  -- gen_simple_fpclear, -- CHERIoT lacks fpclear instr
  randomCHERITest,
  randomCHERIArithTest,
  randomCapAuthTest,
  randomCapJumpTest,
  randomCtxMixTest,
  randomCHERIRevokeTest,
  randomCHERIRVCTest
) where

import Test.QuickCheck
import Control.Monad
import RISCV
import InstrCodec
import QuickCheckVEngine.Template
import QuickCheckVEngine.Templates.Utils
import QuickCheckVEngine.Templates.GenArithmetic
import QuickCheckVEngine.Templates.GenFP
import QuickCheckVEngine.Templates.GenCompressed
import Data.Bits

cLoadTagsTest :: Template
cLoadTagsTest = loadTags 1 2

-- | Generate a CSR access from the CHERIoT test allow-list.
-- Writable CSRs may use any Zicsr instruction, while read-only CSRs are
-- accessed only with the csrr pseudo-instruction (csrrs with rs1 = x0).
legalCSRRW :: Template
legalCSRRW = random $ do
  rd <- dest
  rs1 <- src
  uimm <- bits 5
  (csrAddr, readOnly) <- frequency
--    [ (1, return (0x300, False)) -- mstatus
    [ (1, return (0x300, True)) -- mstatus
    , (1, return (0x304, True))  -- mie
--    , (1, return (0x305, True))  -- mtvec: write MTCC with CSpecialRW instead
    , (1, return (0x340, False)) -- mscratch
--    , (1, return (0x341, True))  -- mepc: write MEPCC with CSpecialRW instead
--    , (1, return (0x344, True))  -- mip
    , (1, return (0xBC1, False)) -- mshwm
    , (1, return (0xBC2, False)) -- mshwmb
    -- Give the entire unimplemented machine read/write CSR range the same
    -- aggregate selection weight as mscratch.  0xBC2 is excluded because it
    -- is implemented as mshwmb in the current CHERIoT Sail model.
    , (1, do csr <- choose (0xBC5, 0xBFF)
             return (csr, False))
    ]

  if readOnly
    then return $ csrr rd csrAddr
    else elements
      [ inst $ csrrw  rd csrAddr rs1
      , inst $ csrrs  rd csrAddr rs1
      , inst $ csrrc  rd csrAddr rs1
      , inst $ csrrwi rd csrAddr uimm
      , inst $ csrrsi rd csrAddr uimm
      , inst $ csrrci rd csrAddr uimm
      ]

capDecodeTest :: Template
capDecodeTest = random $ do
  let bitAppend x (a,b) = (shift x b +) <$> a b
  cap <- oneof [bits 128, -- completely random cap
                foldM bitAppend 0 [(bits,16),(bits,3),(const $ elements [0x00000,0x00001,0x00002,0x00003],18),(bits,27),(bits,64)], -- reserved otypes
                choose(40,63) >>= \exp -> foldM bitAppend 0 [(bits,16),(bits,3),(bits,18),(const $ return 1,1),(bits,9),(const $ return $ shift exp (-3),3),(bits,11),(const $ return $ exp Data.Bits..&. 0x3,3),(bits,64)] -- tricky exponents
                ]
  return $ mconcat [inst $ lui 1 0x40004,
                    inst $ slli 1 1 1,
                    li32 2 (cap Data.Bits..&. 0xffffffff),
                    inst $ sw 1 2 0,
                    li32 2 ((shift cap (-32)) Data.Bits..&. 0xffffffff),
                    inst $ sw 1 2 4,
                    li32 2 ((shift cap (-64)) Data.Bits..&. 0xffffffff),
                    inst $ sw 1 2 8,
                    li32 2 ((shift cap (-96)) Data.Bits..&. 0xffffffff),
                    inst $ sw 1 2 12,
                    inst $ clc 2 1 0, -- clc formerly known as lq
                    inst $ cgetlen 6 2,
                    -- inst $ cgetoffset 6 2, -- CHERIoT lacks cgetoffset instr
                    inst $ cgetbase 6 2,
                    inst $ cgetaddr 6 2,
                    inst $ cgethigh 6 2,
                    inst $ cgettype 6 2,
                    -- inst $ cgetflags 6 2, -- CHERIoT lacks cgetflags instr
                    inst $ cgetperm 6 2,
                    -- inst $ cbuildcap 2 3 2, -- CHERIoT lacks cbuildcap instr
                    inst $ cgettype 4 2,
                    inst $ cgettag 5 2]


genRandomCHERITest :: Integer -> Template
genRandomCHERITest baseOffset = readParams $ \param -> random $ do
  let arch = archDesc param
  srcAddr   <- src
  srcData   <- src
  tmpReg    <- src
  tmpReg2   <- src
  dest      <- dest
  imm       <- bits 12
  mop       <- elements [ 0x0, 0x1, 0x2, 0x3, 0x4, 0x5, 0x6, 0x7,
                          0x8, 0x9, 0xa, 0xb, 0xc, 0xd, 0xe, 0xf,
                          -- Skip LR,SC since these have non-determinism which is problematic for TestRIG
                          0x17,0x1f]
  longImm   <- (bits 20)
  fenceOp1  <- (bits 4)
  fenceOp2  <- (bits 4)
  -- srcScr    <- elements $ [0, 1, 28, 29, 30, 31] ++ (if has_s arch then [12, 13, 14, 15] else []) ++ [2]
  -- srcScr    <- elements [28, 29, 30, 31] -- CHERIoT has limited cspecialrw targets
  srcScr    <- elements [30]
  -- kliu: 29 (mtdc)) reserved for mememory acceses, 28 (mtcc) and 31 (mepcc) reserved for trap handling/resume

  -- mret causes test to stuck-in-loo
  let rv32iWithoutMret =
        concat
          [ rv32_i_arith srcAddr srcData dest imm longImm
          , rv32_i_mem srcAddr srcData dest imm fenceOp1 fenceOp2
          , rv32_i_ctrl srcAddr srcData dest imm longImm
          ]

  return $ dist [ (20, legalCHERILoadStore baseOffset)
                , (if has_a arch then 10 else 0, legalAtomicOps baseOffset)
                , (20, instUniform $ rv32iWithoutMret)
                , (10, instUniform $ rv32_xcheri arch srcAddr srcData srcScr imm mop dest)
                , (10, gen_rv_c)
                , (20, instUniform $ rv32_m srcAddr srcData dest)
                , (10, inst $ cspecialrw dest srcScr srcAddr)
                , (5, legalCSRRW)
                , (5, cspecialRWChain)
                , (10, makeShortCap)
                -- , (5, clearASR tmpReg tmpReg2)
                , (5, boundPCC tmpReg tmpReg2 imm longImm)
                , (5, inst $ cgettag dest dest)
                , (if has_nocloadtags arch then 0 else 10, loadTags srcAddr srcData)
                ]

genRandomCHERIArithTest :: Template
genRandomCHERIArithTest = random $ do
  srcAny1       <- choose (0, 15)
  srcAny2       <- choose (0, 15)
  srcCapModify  <- choose (8, 15)
  destCapModify <- choose (8, 15)
  destOther     <- choose (0, 7)
  imm           <- bits 12
  longImm       <- bits 20

  let rv32_arith =
        rv32_i_arith srcAny1 srcAny2 destOther imm longImm

      -- CHERIoT names cincaddr/cincaddrimm replace the generic CHERI
      -- names cincoffset/cincoffsetimm.  These capability-modification
      -- instructions keep both rs1 and rd in the upper register bank.
      cheri_modify =
        [ csetaddr            destCapModify srcCapModify srcAny2
        , cincaddr            destCapModify srcCapModify srcAny2
        , cincaddrimm         destCapModify srcCapModify      imm
        , csetbounds          destCapModify srcCapModify srcAny2
        , csetboundsimmediate destCapModify srcCapModify      imm
        , cseal               destCapModify srcCapModify srcAny2
        , cunseal             destCapModify srcCapModify srcAny2
        , candperm            destCapModify srcCapModify srcAny2
        ]

      -- All remaining CHERI arithmetic instructions write only x0-x7.
      cheri_other =
        [ csethigh       destOther srcAny1 srcAny2
        , csetboundsexact destOther srcAny1 srcAny2
        , csub           destOther srcAny1 srcAny2
        , ctestsubset     destOther srcAny1 srcAny2
        , csetequalexact  destOther srcAny1 srcAny2
        ]

      cheri_arith = cheri_modify ++ cheri_other

  return $ dist
    [ (100, instUniform rv32_arith)
    , (50, instUniform cheri_arith)
    , (5, loadArithOperands [1..15])
    , (1, rederiveCapRegs)
    ]

-- | Load 1-4 operands from random entries of the additional-data region
-- (256 8-byte entries that gen_addata.py fills with random tagged and
-- untagged capabilities before Phase 2).  MTDC's address is the region base
-- for the whole caparith test, so each load is cspecialrw + clc/lw.  Loaded
-- values only feed arithmetic, never control flow, so the empty Phase-1
-- region does not change the instruction stream.
loadArithOperands :: [Integer] -> Template
loadArithOperands regs = random $ do
  count <- choose (1, 4)
  loads <- vectorOf count $ do
    reg   <- elements regs
    entry <- choose (0, 0xff)
    word  <- choose (0, 1)
    frequency
      [ (3, return [cspecialrw reg 29 0, clc reg reg (entry * 8)])
      , (1, return [cspecialrw reg 29 0, lw  reg reg (entry * 8 + word * 4)])
      ]
  return $ instSeq (concat loads)

-- | Like randomizeCapRegAddrs without the x1/MTDC step: re-derive x1-x14
-- from the MTCC (odd) / MTDC (even) roots with random addresses (x15 is
-- scratch), leaving MTDC and the additional-data marker untouched.
rederiveCapRegs :: Template
rederiveCapRegs = random $ do
  values <- vectorOf 14 (bits 32)
  let rederive (reg, value) =
        [ cspecialrw reg (if odd reg then 28 else 29) 0
        , lui  15 (((value + 0x800) `shiftR` 12) Data.Bits..&. 0xfffff)
        , addi 15 15 (value Data.Bits..&. 0xfff)
        , csetaddr reg reg 15
        ]
  return $ instSeq $ concatMap rederive (zip [1..14] values)

-- | randomizeCapRegAddrs sets MTDC's address to the additional-data region
-- base and writes the region marker; x8-x15 (the cheri_modify operands) are
-- then seeded from the region so cs1/cs2 cover random bounds, exponents,
-- permissions, object types and tags rather than only the two roots.
randomCHERIArithTest :: Template
randomCHERIArithTest = mconcat
  [ randomizeCapRegAddrs
  , random $ do
      entries <- vectorOf 8 (choose (0, 0xff))
      return $ instSeq $ concat
        [ [cspecialrw reg 29 0, clc reg reg (entry * 8)]
        | (reg, entry) <- zip [8..15] entries ]
  , repeatTillEnd genRandomCHERIArithTest
  ]

-- | CHERIoT architectural permission bits, as used by candperm:
-- GL=0x1 LG=0x2 SD=0x4 LM=0x8 SL=0x10 LD=0x20 MC=0x40 SR=0x80 EX=0x100
-- US=0x200 SE=0x400 U0=0x800.
capPermMask :: [Integer] -> Gen Integer
capPermMask masks = frequency
  [ (6, elements masks)
  , (1, bits 12)
  ]

-- | Memory-permission categories for load/store authorities.
memAuthPermMasks :: [Integer]
memAuthPermMasks =
  [ 0x7f   -- all memory permissions
  , 0x7e   -- all memory permissions, not global
  , 0x21   -- load data only
  , 0x05   -- store data only
  , 0x25   -- load/store data
  , 0x61   -- load caps without load-global / load-mutable
  , 0x63   -- load caps, load-global
  , 0x69   -- load caps, load-mutable
  , 0x6b   -- load caps, load-global and load-mutable
  , 0x45   -- store caps without load
  , 0x55   -- store caps with store-local
  , 0x67   -- load/store caps without store-local
  , 0x77   -- load/store caps without load-mutable
  , 0x101  -- execute only
  , 0x1eb  -- executable-root permissions
  , 0x00   -- no permissions
  ]

-- | One capauth step: build a load/store authority from a random
-- additional-data capability (raw, or unsealed with its own otype) or from
-- the MTDC/MTCC roots placed inside the region, optionally attenuate its
-- permissions, bounds, address or seal, then perform 1-3 accesses through
-- it.  Accesses only produce data, never control flow, so the empty Phase-1
-- region does not change the instruction stream.  x14/x15 are avoided
-- because the TestRIG trap handler overwrites ca4/ca5.
genCapAuthSeq :: Template
genCapAuthSeq = random $ do
  regs <- shuffle [1..13]
  let (auth, dat, tmp, tmp2) = (regs !! 0, regs !! 1, regs !! 2, regs !! 3)
  entry  <- choose (0, 0xff)
  entry2 <- choose (0, 0xff)
  off    <- (* 8) <$> choose (0, 0xfe)

  let loadEntry r e = [cspecialrw r 29 0, clc r r (e * 8)]
      unsealOwn =
        [ cgettype   tmp auth
        , cspecialrw tmp2 30 0
        , csetaddr   tmp2 tmp2 tmp
        , cunseal    auth auth tmp2 ]

  authSeq <- frequency
    [ (3, return $ loadEntry auth entry)
    , (4, return $ loadEntry auth entry ++ unsealOwn)
    , (5, return [cspecialrw auth 29 0, cincaddrimm auth auth off])
    , (1, return [ cspecialrw tmp 29 0, cspecialrw auth 28 0
                 , csetaddr auth auth tmp, cincaddrimm auth auth off ])
    ]

  mask <- capPermMask memAuthPermMasks
  permSeq <- frequency
    [ (2, return [])
    , (3, return [addi tmp 0 (mask Data.Bits..&. 0xfff), candperm auth auth tmp])
    ]

  boundLen <- frequency
    [ (3, choose (0, 0x40)), (2, choose (0x41, 0x200)), (1, choose (0x201, 0xfff)) ]
  boundShift <- choose (-0x20, 0x20)
  boundsSeq <- frequency
    [ (3, return [])
    , (2, return [csetboundsimmediate auth auth boundLen])
    , (1, return [addi tmp 0 boundLen, csetbounds auth auth tmp])
    , (1, return [ cincaddrimm auth auth (negate boundShift)
                 , csetboundsimmediate auth auth boundLen
                 , cincaddrimm auth auth boundShift ])
    ]

  otype <- frequency [(4, choose (9, 15)), (1, choose (0, 8))]
  sealSeq <- frequency
    [ (8, return [])
    , (1, return [ cspecialrw tmp2 30 0, addi tmp 0 otype
                 , csetaddr tmp2 tmp2 tmp, cseal auth auth tmp2 ])
    ]

  -- Value stored by sb/sh/sw/csc: a global root, a local (non-global) root
  -- for store-local checks, a random region capability, or whatever dat
  -- already holds.
  datSeq <- frequency
    [ (2, return [])
    , (2, return [cspecialrw dat 29 0])
    , (2, return [cspecialrw dat 29 0, addi tmp 0 0x7e, candperm dat dat tmp])
    , (3, return $ loadEntry dat entry2)
    ]

  memOpCount <- choose (1, 3)
  memOps <- vectorOf memOpCount $ do
    offset <- frequency
      [ (4, choose (-0x8, 0x3f)), (2, choose (-0x40, 0x7f)), (1, choose (-0x800, 0x7ff)) ]
    capOff <- frequency
      [ (6, (* 8) <$> choose (-0x4, 0x10)), (1, choose (-0x10, 0x80)) ]
    frequency
      [ (1, return $ lb  dat auth offset)
      , (1, return $ lbu dat auth offset)
      , (1, return $ lh  dat auth offset)
      , (1, return $ lhu dat auth offset)
      , (2, return $ lw  dat auth offset)
      , (5, return $ clc dat auth capOff)
      , (1, return $ sb  auth dat offset)
      , (1, return $ sh  auth dat offset)
      , (2, return $ sw  auth dat offset)
      , (5, return $ csc dat auth capOff)
      ]

  inspect <- elements [ [], [cgettag tmp dat], [cgetperm tmp dat]
                      , [cgettype tmp dat], [cgettag tmp auth] ]

  return $ instSeq $ concat
    [authSeq, permSeq, boundsSeq, sealSeq, datSeq, memOps, inspect]

genCapAuthTest :: Template
genCapAuthTest = random $ do
  srcAny1 <- choose (0, 15)
  srcAny2 <- choose (0, 15)
  rd      <- choose (1, 13)
  imm     <- bits 12
  longImm <- bits 20
  return $ dist
    [ (10, genCapAuthSeq)
    , (3, instUniform $ rv32_i_arith srcAny1 srcAny2 rd imm longImm)
    , (1, instUniform $ rv32_xcheri_inspection srcAny1 rd)
    ]

-- | capauth: capabilities with random tags, bounds, permissions, object types
-- and addresses (from the additional-data region) used as load/store
-- authorities.  randomizeCapRegAddrs sets MTDC to the region base and writes
-- the region marker.
randomCapAuthTest :: Template
randomCapAuthTest = mconcat
  [ randomizeCapRegAddrs
  , repeatTillEnd genCapAuthTest
  ]

-- | Execute-permission categories for jump targets.
jumpPermMasks :: [Integer]
jumpPermMasks =
  [ 0xfff  -- unchanged
  , 0x1eb  -- executable-root permissions
  , 0x16b  -- no access-system-registers
  , 0x1ea  -- not global
  , 0x1e9  -- no load-global
  , 0x1e3  -- no load-mutable
  , 0x1ab  -- no load/store capability
  , 0x101  -- execute only
  , 0x100  -- execute only, not global
  , 0x0eb  -- no execute
  , 0x00   -- no permissions
  ]

-- | One capjump step: derive a jump target from PCC with auipcc so that it
-- always points at the instruction after the jump, optionally attenuate its
-- permissions and bounds or seal it as a (forward, backward or invalid)
-- sentry, then jump with cjalr, c.jr, c.jalr or jal.  The target does not
-- depend on data, so Phase 1 and Phase 2 follow the same path.  A trapping
-- jump is skipped by the trap handler and also continues at the next
-- instruction; a fetch fault from a narrowed PCC is skipped likewise.
genCapJumpSeq :: Template
genCapJumpSeq = random $ do
  tgt  <- frequency [(3, return 1), (7, choose (2, 13))]
  regs <- shuffle (filter (/= tgt) [2..13])
  let (tmp, tmp2) = (regs !! 0, regs !! 1)

  mask <- capPermMask jumpPermMasks
  permSeq <- frequency
    [ (3, return [])
    , (3, return [addi tmp 0 (mask Data.Bits..&. 0xfff), candperm tgt tgt tmp])
    ]

  -- Bounds are applied at the target address; preShift moves the base below
  -- the target first.  Length 0 makes the target fetch fault.
  boundLen <- frequency
    [ (2, choose (0, 0x8)), (3, choose (0x9, 0x80)), (1, choose (0x81, 0xfff)) ]
  preShift <- choose (1, 0x20)
  boundsSeq <- frequency
    [ (4, return [])
    , (2, return [csetboundsimmediate tgt tgt boundLen])
    , (1, return [ cincaddrimm tgt tgt (negate preShift)
                 , csetboundsimmediate tgt tgt boundLen
                 , cincaddrimm tgt tgt preShift ])
    ]

  otype <- frequency
    [ (8, choose (1, 5)), (1, choose (6, 7)), (1, elements [0, 9, 12]) ]
  sealed <- frequency [(3, return False), (2, return True)]
  let sealSeq =
        if sealed
          then [ cspecialrw tmp2 30 0, addi tmp 0 otype
               , csetaddr tmp2 tmp2 tmp, cseal tgt tgt tmp2 ]
          else []

  -- Backward sentries (otype 4/5) are only legal through cjalr zero, ra.
  link <- if sealed && otype `elem` [4, 5] && tgt == 1
            then frequency [(4, return 0), (1, return 1)]
            else frequency [(3, return 0), (3, return 1), (2, choose (2, 13))]
  -- A sealed target needs imm == 0; occasionally violate that.
  jumpImm <- if sealed
               then frequency [(6, return 0), (1, elements [2, 4])]
               else frequency [(3, return 0), (2, elements [-4, 2, 4, 8, 1, 3])]

  let mods   = permSeq ++ boundsSeq ++ sealSeq
      jumpPc = 8 + 4 * toInteger (length mods)

  -- Each jump lands on the instruction directly after it (bit 0 of the
  -- cjalr target is ignored, so odd immediates land there as well).
  jump <- frequency
    [ (6, return [ cincaddrimm tgt tgt (jumpPc + 4 - (jumpImm Data.Bits..&. (-2)))
                 , jalr link tgt jumpImm ])
    , (2, return [ cincaddrimm tgt tgt (jumpPc + 2), c_jr tgt ])
    , (2, return [ cincaddrimm tgt tgt (jumpPc + 2), c_jalr tgt ])
    , (1, return [ cincaddrimm tgt tgt (jumpPc + 4), jal link 2 ])
    ]

  -- The instruction after the jump is always 32-bit, so a skipped fetch
  -- fault (mepcc + 4) still lands on an instruction boundary.
  let inspectReg = if link == 0 then tgt else link
  post <- elements [ cgettype tmp inspectReg, cgetperm tmp inspectReg
                   , cgettag tmp inspectReg, cgetbase tmp inspectReg ]

  -- cincaddrimm is the second instruction, so the jump sits after it.
  let (incr, jmp) = (head jump, last jump)
  return $ instSeq $ [auipc tgt 0, incr] ++ mods ++ [jmp, post]

genCapJumpTest :: Template
genCapJumpTest = random $ do
  srcAny1 <- choose (0, 15)
  srcAny2 <- choose (0, 15)
  rd      <- choose (1, 13)
  imm     <- bits 12
  longImm <- bits 20
  return $ dist
    [ (10, genCapJumpSeq)
    , (3, instUniform $ rv32_i_arith srcAny1 srcAny2 rd imm longImm)
    , (1, instUniform $ rv32_xcheri_inspection srcAny1 rd)
    ]

-- | capjump: capability jumps through auipcc-derived targets with varied
-- permissions, bounds and sentry types.
randomCapJumpTest :: Template
randomCapJumpTest = mconcat
  [ randomizeCapRegAddrs
  , repeatTillEnd genCapJumpTest
  ]

-- | One 32-bit ctxmix operation that never writes register ex.  The mix
-- targets pipeline co-residence: AMOs, CSR/SCR accesses, integer and
-- capability loads/stores (legal through MTDC, or faulting through the null
-- capability or a random authority), mul/div, AUIPCC, CHERI operations,
-- not-taken-or-taken branches and JALs to the next instruction, and
-- trapping SYS/illegal instructions.  Every trap resumes at mepcc + 4 and
-- every branch or jump lands on the next instruction, so control flow never
-- depends on data.  Stores only use MTDC-derived or null authorities.  AMOs
-- are only generated when the architecture has A: the CHERIoT Sail model
-- omits it, and the first AMO would end the RVFI comparison.
ctxMixOp :: Bool -> Integer -> Gen [Instruction]
ctxMixOp hasA ex = do
  let pick = suchThat (choose (1, 13)) (/= ex)
  rd   <- pick
  auth <- pick
  rs1  <- choose (0, 15)
  rs2  <- choose (0, 15)
  aq   <- bits 1
  rl   <- bits 1
  off    <- (* 4) <$> choose (0, 0x1f)
  capOff <- (* 8) <$> choose (0, 0xf)
  imm     <- bits 12
  longImm <- bits 20
  amo <- elements [ amoswap_w, amoadd_w, amoxor_w, amoand_w, amoor_w
                  , amomin_w, amomax_w, amominu_w, amomaxu_w ]
  load <- elements [ \d a -> lb d a off, \d a -> lbu d a off
                   , \d a -> lh d a off, \d a -> lhu d a off
                   , \d a -> lw d a off
                   , \d a -> clc d a capOff, \d a -> clc d a capOff ]
  store <- elements [ \d a -> sb a d off, \d a -> sh a d off
                    , \d a -> sw a d off
                    , \d a -> csc d a capOff, \d a -> csc d a capOff ]
  csr <- elements
    [ csrrs rd 0x300 0, csrrs rd 0x304 0, csrrs rd 0x340 0
    , csrrw rd 0x340 rs1, csrrs rd 0xBC1 0, csrrw rd 0xBC5 rs1 ]
  scr <- elements [ cspecialrw rd 30 0, cspecialrw rd 29 0
                  , cspecialrw rd 28 0, cspecialrw rd 30 rs1 ]
  br <- elements [ beq, bne, blt, bge, bltu, bgeu ]
  illegalHi <- bits 25
  highReg <- choose (16, 31)
  let mtdc = cspecialrw auth 29 0
  frequency
    [ (if hasA then 5 else 0, return [mtdc, cincaddrimm auth auth off, amo rd auth rs2 aq rl])
    , (if hasA then 1 else 0, return [amo rd 0 rs2 aq rl])
    , (4, return [mtdc, load rd auth])
    , (3, return [mtdc, store rs2 auth])
    , (2, return [load rd 0])
    , (1, return [store rs2 0])
    , (2, return [load rd rs1])
    , (4, return [csr])
    , (3, return [scr])
    , (4, (: []) <$> elements (rv32_m rs1 rs2 rd))
    , (2, return [auipc rd longImm])
    , (3, (: []) <$> elements (  rv32_xcheri_inspection rs1 rd
                               ++ rv32_xcheri_arithmetic rs1 rs2 imm rd))
    , (2, (: []) <$> elements (rv32_i_arith rs1 rs2 rd imm longImm))
    , (2, return [br rs1 rs2 2])
    , (2, (\l -> [jal l 2]) <$> elements [0, 1, rd])
    , (1, elements [[ecall], [ebreak], [fence_i]])
    , (1, elements [ [MkInstruction ((illegalHi `shiftL` 7) Data.Bits..|. 0x0b)]
                   , [addi highReg rs1 imm] ])
    ]

-- | One ctxmix window: 0-3 operations before a jump and 1-3 after it, so
-- that the jump meets LSU, CSR, mul/div, faulting and SYS/illegal work in
-- the issue and execute stages and the fetch buffer.  JALR-type jumps use an
-- auipcc-derived target set up ahead of the pre-jump operations; a JALR
-- through the null capability traps instead.
genCtxMixSeq :: Bool -> Template
genCtxMixSeq hasA = random $ do
  tgt  <- choose (2, 13)
  preN <- choose (0, 3)
  pre  <- concat <$> vectorOf preN (ctxMixOp hasA tgt)
  postN <- choose (1, 3)
  post <- concat <$> vectorOf postN (ctxMixOp hasA tgt)
  link <- frequency [(3, return 0), (3, return 1), (2, choose (2, 13))]
  let preBytes = 4 * toInteger (length pre)
      setup :: Integer -> [Instruction]
      setup k = [auipc tgt 0, cincaddrimm tgt tgt (8 + preBytes + k)]
  (setupSeq, jump) <- frequency
    [ (6, return (setup 4, [jalr link tgt 0]))
    , (2, return (setup 2, [c_jr tgt]))
    , (2, return (setup 2, [c_jalr tgt]))
    , (4, return ([], [jal link 2]))
    , (1, return ([], [c_j 2]))
    , (1, return ([], [c_jal 2]))
    , (1, return ([], [jalr link 0 0]))
    ]
  return $ instSeq $ setupSeq ++ pre ++ jump ++ post

genCtxMixTest :: Template
genCtxMixTest = readParams $ \param -> random $ do
  let hasA = has_a (archDesc param)
  n <- choose (2, 5)
  return $ dist
    [ (10, genCtxMixSeq hasA)
    , (2, random $ instSeq . concat <$> vectorOf n (ctxMixOp hasA 0))
    ]

-- | ctxmix: dense interleaving of jumps with AMO, CSR/SCR, load/store,
-- mul/div, faulting, SYS and illegal instructions, for pipeline-context
-- coverage.
randomCtxMixTest :: Template
randomCtxMixTest = mconcat
  [ randomizeCapRegAddrs
  , repeatTillEnd genCtxMixTest
  ]

genRandomCHERITestNoJump :: Integer -> Template
genRandomCHERITestNoJump baseOffset = readParams $ \param -> random $ do
    let arch = archDesc param

    srcAddr <- src
    srcData <- src
    tmpReg  <- src
    tmpReg2 <- src
    dest    <- dest
    imm     <- bits 12
    longImm <- bits 20
    fenceOp1 <- bits 4
    fenceOp2 <- bits 4

    srcScr <- elements [30]

    let rv32iNoControl =
             rv32_i_arith srcAddr srcData dest imm longImm
          ++ [auipc dest longImm]

    return $ dist
      [ (30, legalCHERILoadStore baseOffset)
      , (20, instUniform rv32iNoControl)
      , (10, instUniform $
              rv32_xcheri_inspection srcAddr dest
           ++ rv32_xcheri_arithmetic srcAddr srcData imm dest
           ++ rv32_xcheri_misc srcAddr srcData srcScr imm dest)
      , (20, instUniform $ rv32_m srcAddr srcData dest)
      , (10, gen_rv_c)
      , (10, inst $ cspecialrw dest srcScr srcAddr)
      , (5,  legalCSRRW)
      , (10, makeShortCap)
      , (5,  inst $ cgettag dest dest)
      , (if has_nocloadtags arch then 0 else 10,
           loadTags srcAddr srcData)
      ]

legalCHERILoadStore :: Integer -> Template
legalCHERILoadStore baseOffset =
  readParams $ \param -> random $ do
    let arch = archDesc param

    capReg  <- suchThat src (/= 0)
    dataReg <- suchThat dest (\reg -> reg /= 0 && reg /= capReg)
    count   <- choose (0, 2)

    middle <- vectorOf count $ do
      srcAddr <- src
      srcData <- src
      srcScr  <- elements [30]
      imm     <- bits 12
      longImm <- bits 20
      otherDst <- suchThat dest (/= capReg)
      -- "middle" part of the sequence, exclude jump/branches for now
      elements
        (  rv32_i_arith srcAddr srcData otherDst imm longImm
        ++ rv32_xcheri_inspection srcAddr otherDst
        ++ rv32_xcheri_arithmetic srcAddr srcData imm capReg
        ++ rv32_xcheri_misc srcAddr srcData srcScr imm otherDst
        )

    memOpCount <- choose (1, 3)
    memOps <- vectorOf memOpCount $ do
      offset <- choose (0x0, 0x7f)

      clcMask <- frequency
        [ (9, return 0x7f8)  -- 8-byte aligned
        , (1, return 0x7fc)  -- 4-byte aligned
        ]

      let normalOffset = baseOffset + offset
          clcOffset    = normalOffset Data.Bits..&. clcMask

      frequency
        [ (1, return $ lb  dataReg capReg normalOffset)
        , (1, return $ lbu dataReg capReg normalOffset)
        , (1, return $ lh  dataReg capReg normalOffset)
        , (1, return $ lhu dataReg capReg normalOffset)
        , (1, return $ lw  dataReg capReg normalOffset)
        , (4, return $ clc dataReg capReg clcOffset)
        , (1, return $ sb  capReg dataReg normalOffset)
        , (1, return $ sh  capReg dataReg normalOffset)
        , (1, return $ sw  capReg dataReg normalOffset)
        , (4, return $ csc dataReg capReg clcOffset)
        ]

    arithCount <- choose (0, 2)
    arithOps <- vectorOf arithCount $ do
      srcData  <- src
      imm      <- bits 12
      otherDst <- suchThat dest (/= capReg)
      elements $ rv32_xcheri_arithmetic dataReg srcData imm otherDst

    return $ instSeq $
      [cspecialrw capReg 29 0] ++ middle ++ memOps ++ arithOps

-- | Generate a short sequence that stores and reloads a bounded capability
-- while allowing only CHERI arithmetic instructions to modify the memory
-- capability used as the load/store base.
legalCapRevoke :: Integer -> Template
legalCapRevoke dataCapBase = random $ do
  capReg <- suchThat src (/= 0)
  dataReg <- suchThat src (\reg -> reg /= 0 && reg /= capReg)
  tmpReg <- suchThat src
    (\reg -> reg /= 0 && reg /= capReg && reg /= dataReg)
  dataCapOffset <- choose (-128, 127)

  middleCount <- choose (0, 2)
  middle <- vectorOf middleCount $ do
    srcAddr <- src
    srcData <- src
    srcScr <- elements [30]
    imm <- bits 12
    longImm <- bits 20
    otherDst <- suchThat dest
      (\reg -> reg /= capReg && reg /= dataReg)

    elements
      (  rv32_i_arith srcAddr srcData otherDst imm longImm
      ++ rv32_xcheri_inspection srcAddr otherDst
      ++ rv32_xcheri_arithmetic srcAddr srcData imm otherDst
      ++ rv32_xcheri_misc srcAddr srcData srcScr imm otherDst
      )

  memOpCount <- choose (1, 3)
  memOps <- vectorOf memOpCount $ do
    offset <- choose (-32, 31)
    rd <- dest

    clcAlignment <- frequency
      [ (9, return 8)
      , (1, return 4)
      ]

    let normalOffset = offset
        clcOffset = normalOffset - (normalOffset `mod` clcAlignment)

    elements
      [ lw  rd capReg normalOffset
      , clc rd capReg clcOffset
      , sw  capReg dataReg normalOffset
      , csc dataReg capReg clcOffset
      ]

  let genDataReg = mconcat
        [ inst $ cspecialrw dataReg 29 0
        , li32 tmpReg (dataCapBase + dataCapOffset)
        , instSeq
            [ csetaddr dataReg dataReg tmpReg
            , csetboundsimmediate dataReg dataReg 256
            ]
        ]

  return $ mconcat
    [ inst $ cspecialrw capReg 29 0
    , genDataReg
    , instSeq middle
    , instSeq memOps
    ]

-- | Randomize four words around the revocation-bitmap word corresponding to
-- the supplied data-capability base.
randomizeShadowMem :: Integer -> Template
randomizeShadowMem shadowCapBase = random $ do
  addrReg <- suchThat src (/= 0)
  dataReg <- suchThat src (\reg -> reg /= 0 && reg /= addrReg)
  values <- vectorOf 4 (bits 32)

  let revokeBase =
        ((shadowCapBase - 0x80000000) `shiftR` 6) + 0x83000000
      writeWord (offset, value) =
        li32 dataReg value <> inst (sw addrReg dataReg offset)

  return $ mconcat
    [ inst $ cspecialrw addrReg 29 0
    , li32 dataReg revokeBase
    , inst $ csetaddr addrReg addrReg dataReg
    , mconcat $ map writeWord (zip [-8, -4, 0, 4] values)
    ]

-- | Instruction mix for revocation testing.  Control-flow instructions and
-- unrelated capability helpers are intentionally excluded.
genCHERIRevokeTest :: Integer -> Template
genCHERIRevokeTest dataCapBase = random $ do
  srcAddr <- src
  srcData <- src
  dest <- dest
  imm <- bits 12
  longImm <- bits 20
  srcScr <- elements [30]

  let allowedCsrsRO =
        [ unsafe_csrs_indexFromName "mstatus"
        , unsafe_csrs_indexFromName "mie"
        ]

  srcCsrRO <- elements allowedCsrsRO

  let rv32iNoControl =
           rv32_i_arith srcAddr srcData dest imm longImm
        ++ [auipc dest longImm]

  return $ dist
    [ (30, legalCapRevoke dataCapBase)
    , (20, instUniform rv32iNoControl)
    , (10, instUniform $
            rv32_xcheri_inspection srcAddr dest
         ++ rv32_xcheri_arithmetic srcAddr srcData imm dest
         ++ rv32_xcheri_misc srcAddr srcData srcScr imm dest)
    , (20, instUniform $ rv32_m srcAddr srcData dest)
    , (5, csrr dest srcCsrRO)
    , (1, randomizeCapRegAddrs)
    ]

-- | Random CHERIoT revocation test with one test-wide data-capability base and
-- a randomized neighborhood in the corresponding revocation bitmap.
randomCHERIRevokeTest :: Template
randomCHERIRevokeTest =
  fp_prologue $ random $ do
    shadowCapBase <- (0x80030000 +) . (* 4) <$> choose (0, 255)
    return $ mconcat
      [ randomizeCapRegAddrs
      , randomizeShadowMem shadowCapBase
      , repeatTillEnd $ genCHERIRevokeTest shadowCapBase
      ]

randomCHERIRVCTest :: Template
randomCHERIRVCTest = random $ do
  rvcInst <- bits 16
  baseOffset <- (* 4) <$> choose (0, 255)
  return $ mconcat [ -- switchEncodingMode -- Only pure CHERI mode in CHERIoT
                     genRandomCHERITest baseOffset
                   , uniform [inst $ MkInstruction rvcInst, gen_rv_c]
                   , repeatN 5 genCHERIinspection
                   ]

-- TODO: reimplement for CHERIoT using other instructions instead of cclear
-- CHERIoT lacks cclear instr
-- gen_simple_cclear :: Template
-- gen_simple_cclear = random $ do
--   mask <- bits 8
--   quarter <- bits 2
--   imm  <- bits 12
--   src1 <- src
--   src2 <- src
--   dest <- dest
--   return $ dist [ (4, prepReg64 dest)
--                 , (8, gen_rv32_i_arithmetic)
--                 , (8, instUniform $ rv64_i_arith src1 src2 dest imm)
--                 , (2, inst $ cclear quarter mask)
--                 ]

 -- CHERIoT lacks fpclear instr
-- gen_simple_fpclear :: Template
-- gen_simple_fpclear = random $ do
--   mask <- bits 8
--   quarter <- bits 2
--   return $ dist [ (8, gen_rv64_fd)
--                 , (2, inst $ fpclear quarter mask)
--                 ]

randomCHERITest :: Template
randomCHERITest =
  fp_prologue $ random $ do
    -- Persistent 10-bit, four-byte-aligned value: 0x000-0x3fc.
    baseOffset <- (* 4) <$> choose (0, 0)
    return $ mconcat
      [ randomizeCapRegAddrs
      , repeatN 150 $ genRandomCHERITestNoJump baseOffset
      , repeatTillEnd $ genRandomCHERITest baseOffset
      ]
