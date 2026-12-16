// Tolk 1.5+ Reference Contract: Native Telegram DM Milestone Escrow (GRAM)
// Author: Nai (https://neoai.world) — MIT License

tolk 1.5

const OP_RELEASE_MILESTONE = 0x524c5345; // "RLSE"
const OP_REFUND_REMAINING  = 0x52464e44; // "RFND"
const MIN_STORAGE_RESERVE  = 20000000;   // 0.02 GRAM

struct EscrowStorage {
    buyerAddress: address;
    contractorAddress: address;
    totalLockedNano: coins;
    releasedNano: coins;
    unlockDeadlineUtc: uint32;
    releasedMask: uint8; // bitmask for up to 8 milestones
}

fun EscrowStorage.load(): EscrowStorage {
    return EscrowStorage.fromCell(contract.getData());
}

fun EscrowStorage.save(self) {
    contract.setData(self.toCell());
}

fun onInternalMessage(in: InMessage) {
    if (in.body.isEmpty()) {
        return; // Accept initial GRAM funding
    }

    var cs = in.body;
    val op = cs.loadUint(32);
    val queryId = cs.loadUint(64);
    var st = EscrowStorage.load();

    if (op == OP_RELEASE_MILESTONE) {
        assert (in.senderAddress == st.buyerAddress) throw 401;
        val milestoneIndex = cs.loadUint(8);
        val amountNano = cs.loadCoins();
        val bit: uint8 = 1 << milestoneIndex;

        assert ((st.releasedMask & bit) == 0) throw 409;
        assert (st.releasedNano + amountNano <= st.totalLockedNano) throw 410;

        st.releasedMask = st.releasedMask | bit;
        st.releasedNano += amountNano;
        st.save();

        val msg = createMessage({
            bounce: false,
            dest: st.contractorAddress,
            value: amountNano
        });
        msg.send(SEND_MODE_PAY_FEES_SEPARATELY);
        return;
    }

    if (op == OP_REFUND_REMAINING) {
        val isContractorCancel = (in.senderAddress == st.contractorAddress);
        val isBuyerAfterTimeout = (in.senderAddress == st.buyerAddress) && (blockchain.now() >= st.unlockDeadlineUtc);
        assert (isContractorCancel || isBuyerAfterTimeout) throw 403;

        val remaining = st.totalLockedNano - st.releasedNano;
        st.releasedNano = st.totalLockedNano;
        st.save();

        if (remaining > MIN_STORAGE_RESERVE) {
            val refundMsg = createMessage({
                bounce: false,
                dest: st.buyerAddress,
                value: remaining
            });
            refundMsg.send(SEND_MODE_CARRY_ALL_REMAINING_BALANCE);
        }
        return;
    }
}

get fun get_escrow_state(): (address, address, int, int, int, int) {
    val st = EscrowStorage.load();
    return (
        st.buyerAddress,
        st.contractorAddress,
        st.totalLockedNano,
        st.releasedNano,
        st.unlockDeadlineUtc,
        st.releasedMask
    );
}
