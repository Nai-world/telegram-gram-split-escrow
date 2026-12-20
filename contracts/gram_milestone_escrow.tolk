// Tolk 1.5+ Reference Specification (v1.1 — TVM Safety Hardened)
// Native Telegram DM 3-Milestone Escrow (GRAM)
// Author: Nai (https://neoai.world) — MIT License
//
// SECURITY & DEPLOYMENT STATUS:
// 1. Live production splits on https://neoai.world/apps/gram-split/ use NON-CUSTODIAL
//    direct P2P transfers (Wallet -> Recipient Wallet), holding ZERO user funds in contracts.
// 2. This file is a reference Tolk 1.5 architecture spec for the 1-Tap DM Escrow concept.
//    Before any TON Mainnet deployment with real funds, compile with `tolk >= 1.5` and run
//    full property/fuzz tests in `@ton/sandbox` (including Action Phase & storage fee edge cases).
//
// v1.1 Hardening Changelog (Audit triggered by @neo_ai_admin in @neoai_world_group):
// - Fixed TVM Compute/Action Phase desync (Permanent Fund Lock) by verifying real on-chain
//   `contract.getOriginalBalance()` + caller gas attachment BEFORE mutating `releasedMask`.
// - Fixed arbitrary `amountNano` & `milestoneIndex >= 8` bit-shift overflow by storing
//   immutable per-milestone amounts (`m0Nano`, `m1Nano`, `m2Nano`) in `EscrowStorage`.
// - Added explicit `in.isBounced` guard at message entry.
// - Fixed `OP_REFUND_REMAINING` to sweep actual remaining on-chain balance instead of
//   relying solely on virtual `totalLockedNano - releasedNano` accounting.
// - Exposed real `actualBalanceNano` and `isFullyFunded` in `get_escrow_state()` so UI
//   never displays "Escrow Funded" on an underfunded StateInit deployment.

tolk 1.5

const OP_RELEASE_MILESTONE = 0x524c5345; // "RLSE"
const OP_REFUND_REMAINING  = 0x52464e44; // "RFND"
const OP_SWEEP_CLOSED_DUST = 0x53574550; // "SWEP"

const MIN_STORAGE_RESERVE  = grams("0.02"); // Keep contract alive against storage freeze
const MIN_CALLER_GAS       = grams("0.03"); // Caller pays execution + forward fees
const ALL_3_RELEASED_MASK  = 0x07;          // 0b00000111

struct EscrowStorage {
    buyerAddress: address;
    contractorAddress: address;
    m0Nano: coins;
    m1Nano: coins;
    m2Nano: coins;
    releasedNano: coins;
    unlockDeadlineUtc: uint32;
    releasedMask: uint8;
}

fun EscrowStorage.load(): EscrowStorage {
    return EscrowStorage.fromCell(contract.getData());
}

fun EscrowStorage.save(self) {
    contract.setData(self.toCell());
}

fun EscrowStorage.totalRequiredNano(self): int {
    return self.m0Nano + self.m1Nano + self.m2Nano;
}

fun EscrowStorage.milestoneAmount(self, idx: int): int {
    if (idx == 0) { return self.m0Nano; }
    if (idx == 1) { return self.m1Nano; }
    return self.m2Nano;
}

fun onInternalMessage(in: InMessage) {
    // 1. Ignore bounced messages and plain GRAM top-up transfers
    if (in.isBounced || in.body.isEmpty()) {
        return;
    }

    var cs = in.body;
    val op = cs.loadUint(32);
    val queryId = cs.loadUint(64);
    var st = EscrowStorage.load();

    // Caller must attach gas so forward/compute fees never eat into locked milestone principal
    assert (in.valueNano >= MIN_CALLER_GAS) throw 402;

    // Actual balance held by the contract prior to this incoming trigger message
    val balanceBeforeMsg = contract.getOriginalBalance() - in.valueNano;

    if (op == OP_RELEASE_MILESTONE) {
        assert (in.senderAddress == st.buyerAddress) throw 401;

        val milestoneIndex = cs.loadUint(8);
        assert (milestoneIndex < 3) throw 400;

        val bit: uint8 = 1 << milestoneIndex;
        assert ((st.releasedMask & bit) == 0) throw 409;

        val amountNano = st.milestoneAmount(milestoneIndex);
        assert (amountNano > 0) throw 410;

        // CRITICAL TVM INVARIANT: Verify physical on-chain liquidity BEFORE committing state,
        // preventing Compute Phase commit followed by Action Phase result_code=37 (No Funds).
        assert (balanceBeforeMsg >= amountNano + MIN_STORAGE_RESERVE) throw 412;

        st.releasedMask = st.releasedMask | bit;
        st.releasedNano += amountNano;
        st.save();

        val payoutMsg = createMessage({
            bounce: false,
            dest: st.contractorAddress,
            value: amountNano
        });
        payoutMsg.send(SEND_MODE_PAY_FEES_SEPARATELY);
        return;
    }

    if (op == OP_REFUND_REMAINING) {
        // Contractor can voluntarily cancel anytime; Buyer can refund only after unlockDeadlineUtc
        val isContractorCancel = (in.senderAddress == st.contractorAddress);
        val isBuyerAfterTimeout = (in.senderAddress == st.buyerAddress) && (blockchain.now() >= st.unlockDeadlineUtc);
        assert (isContractorCancel || isBuyerAfterTimeout) throw 403;

        // Mark remaining unreleased slots as closed so no double-action is possible
        st.releasedMask = ALL_3_RELEASED_MASK;
        st.releasedNano = st.totalRequiredNano();
        st.save();

        // Sweep actual on-chain balance back to buyer and destroy ephemeral contract cell
        val refundMsg = createMessage({
            bounce: false,
            dest: st.buyerAddress,
            value: 0
        });
        refundMsg.send(SEND_MODE_CARRY_ALL_REMAINING_BALANCE | SEND_MODE_DESTROY);
        return;
    }

    if (op == OP_SWEEP_CLOSED_DUST) {
        // Once all 3 milestones are paid, allow buyer to reclaim residual storage gas reserve
        assert (in.senderAddress == st.buyerAddress) throw 401;
        assert (st.releasedMask == ALL_3_RELEASED_MASK) throw 409;

        val sweepMsg = createMessage({
            bounce: false,
            dest: st.buyerAddress,
            value: 0
        });
        sweepMsg.send(SEND_MODE_CARRY_ALL_REMAINING_BALANCE | SEND_MODE_DESTROY);
        return;
    }

    throw 0xffff;
}

get fun get_escrow_state(): (address, address, int, int, int, int, int, int, bool) {
    val st = EscrowStorage.load();
    val reqNano = st.totalRequiredNano();
    val remRequired = (reqNano > st.releasedNano) ? (reqNano - st.releasedNano) : 0;
    val curBalance = contract.getOriginalBalance();
    val isFunded = (curBalance >= remRequired + MIN_STORAGE_RESERVE);

    return (
        st.buyerAddress,
        st.contractorAddress,
        reqNano,
        st.releasedNano,
        curBalance,
        st.unlockDeadlineUtc,
        st.releasedMask,
        remRequired,
        isFunded
    );
}
