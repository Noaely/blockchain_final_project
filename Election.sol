// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/**
 * @title Election
 * @dev   Core smart contract for the Blockchain Elections DApp.
 *
 *        Full flow:
 *          1. Admin deploys BalToken, then deploys Election(tokenAddress)
 *          2. Admin transfers all BAL supply to this contract (to fund rewards)
 *          3. Admin sets the Merkle Root (voter registry)
 *          4. Admin adds at least 2 candidates with their policy positions
 *          5. Admin starts the election (fixed window or "start now")
 *          6. Eligible voters cast votes — each receives 10 BAL as reward
 *          7. After the window closes, results and winner are readable on-chain
 *          8. Admin can reset and run a new election cycle without redeployment
 */

// ── External Interface ───────────────────────────────────────────────────────
// We only need two functions from the BAL token contract.
// Using an interface avoids importing the full contract and saves gas.
interface IBalToken {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

contract Election {

    // ── Data Structures ──────────────────────────────────────────────────────

    /**
     * @dev Stores all information about a single candidate.
     *      `opinions` is a fixed array of 5 policy scores (1–100):
     *       [Economy, Security, Environment, Education, Healthcare]
     *      These are used by the proximity voting algorithm.
     */
    struct Candidate {
        uint256 id;
        string  name;
        string  party;
        uint256 voteCount;
        uint256[5] opinions;
    }

    // ── State Variables ──────────────────────────────────────────────────────

    address   public admin;         // Deployer — the only address allowed to call admin functions
    IBalToken public token;         // Reference to the BAL token contract for paying rewards
    uint256   public rewardAmount;  // Tokens sent to each voter: 10 BAL (= 10 * 10^18 units)

    Candidate[] public candidates;  // Dynamic list of all registered candidates

    // Tracks whether a wallet has already voted (prevents double voting)
    mapping(address => bool)    public hasVoted;

    // Stores which candidate each voter chose — stored as candidateId + 1
    // (so 0 means "not voted", 1 means candidate 0, 2 means candidate 1, etc.)
    mapping(address => uint256) public votedFor;

    address[] public voters; // List of all wallet addresses that have voted
                             // Used by resetElection() to efficiently clear the mappings above

    // ── Merkle Tree (Voter Registry) ─────────────────────────────────────────
    // The admin computes a Merkle Tree off-chain from the list of eligible voter addresses.
    // Only the root hash is stored on-chain — this saves gas vs storing every address.
    // When a voter casts a vote they supply a Merkle proof; the contract verifies it matches this root.
    bytes32 public merkleRoot;

    // ── Election Time Window ─────────────────────────────────────────────────
    uint256 public electionStart;      // Unix timestamp — voting opens at this moment
    uint256 public electionEnd;        // Unix timestamp — voting closes at this moment
    bool    public electionConfigured; // True once a time window has been set by the admin

    // ── Events ───────────────────────────────────────────────────────────────
    // Emitted to the blockchain log — readable by the frontend and block explorers.

    event CandidateAdded(uint256 indexed id, string name, string party);
    event ElectionConfigured(uint256 start, uint256 end);
    event MerkleRootSet(bytes32 root);
    event VoteCast(address indexed voter, uint256 indexed candidateId, bool isAnonymous);
    // NOTE: isAnonymous=true means the voter used proximity voting —
    //       but the candidateId is still visible in this event (partial anonymity only)
    event RewardSent(address indexed voter, uint256 amount);
    event ElectionReset();

    // ── Modifiers ────────────────────────────────────────────────────────────

    // Blocks any non-admin caller from executing admin-only functions
    modifier onlyAdmin() {
        require(msg.sender == admin, "Only admin");
        _;
    }

    // Blocks voting outside the configured time window.
    // All three conditions must be true simultaneously:
    //   • A time window has been configured
    //   • Current time is at or after electionStart
    //   • Current time is at or before electionEnd
    modifier electionActive() {
        require(electionConfigured,               "Election not configured");
        require(block.timestamp >= electionStart, "Election not started yet");
        require(block.timestamp <= electionEnd,   "Election has ended");
        _;
    }

    // ── Constructor ──────────────────────────────────────────────────────────

    /**
     * @param _tokenAddress Address of the already-deployed BalToken contract.
     *        The deployer must transfer BAL tokens to this contract after deployment
     *        so there are enough funds to pay voter rewards.
     */
    constructor(address _tokenAddress) {
        admin        = msg.sender;
        token        = IBalToken(_tokenAddress);
        rewardAmount = 10 * 10 ** 18; // 10 BAL in smallest units (18 decimals)
    }

    // ════════════════════════════════════════════════════════════════════════
    //  ADMIN FUNCTIONS
    // ════════════════════════════════════════════════════════════════════════

    /**
     * @notice Add a candidate to the election.
     * @dev    Cannot be called while the election is actively running.
     *         The id is simply the candidate's index in the array.
     * @param _name     Candidate's display name
     * @param _party    Party name (pass "Independent" if none)
     * @param _opinions Five policy scores [Economy, Security, Environment, Education, Healthcare]
     *                  Each value must be between 1 and 100.
     */
    function addCandidate(
        string memory _name,
        string memory _party,
        uint256[5] memory _opinions
    ) external onlyAdmin {
        require(!isActive(), "Cannot add candidates during election");

        uint256 id = candidates.length; // New candidate gets the next sequential id
        candidates.push(Candidate(id, _name, _party, 0, _opinions));
        emit CandidateAdded(id, _name, _party);
    }

    /**
     * @notice Store the Merkle Root of the eligible voter list on-chain.
     * @dev    The root is computed off-chain from all registered voter addresses.
     *         Must be set before configureElection() or startElectionNow() can be called.
     * @param _root keccak256-based Merkle Root hash
     */
    function setMerkleRoot(bytes32 _root) external onlyAdmin {
        merkleRoot = _root;
        emit MerkleRootSet(_root);
    }

    /**
     * @notice Schedule the election to open and close at specific future timestamps.
     * @dev    All pre-conditions must be met before calling:
     *           • Election must not currently be active
     *           • Start must be strictly before end
     *           • Merkle Root must already be set
     *           • At least 2 candidates must exist
     * @param _startTimestamp Unix timestamp when voting opens
     * @param _endTimestamp   Unix timestamp when voting closes
     */
    function configureElection(uint256 _startTimestamp, uint256 _endTimestamp) external onlyAdmin {
        require(!isActive(),                          "Election already active");
        require(_startTimestamp < _endTimestamp,      "Invalid time range");
        require(merkleRoot != bytes32(0),             "Merkle root not set");
        require(candidates.length >= 2,               "Add at least 2 candidates first");

        electionStart      = _startTimestamp;
        electionEnd        = _endTimestamp;
        electionConfigured = true;
        emit ElectionConfigured(_startTimestamp, _endTimestamp);
    }

    /**
     * @notice Start the election immediately and set it to close after N minutes.
     * @dev    Useful for demos and testing. Same pre-conditions as configureElection().
     * @param _durationMinutes How many minutes the election window should last
     */
    function startElectionNow(uint256 _durationMinutes) external onlyAdmin {
        require(!isActive(),              "Election already active");
        require(merkleRoot != bytes32(0), "Merkle root not set");
        require(candidates.length >= 2,   "Add at least 2 candidates first");

        electionStart      = block.timestamp; // Open immediately
        electionEnd        = block.timestamp + (_durationMinutes * 1 minutes);
        electionConfigured = true;
        emit ElectionConfigured(electionStart, electionEnd);
    }

    /**
     * @notice Reset the contract state to allow a brand-new election cycle.
     * @dev    Clears all candidates, votes, and the time window.
     *         The Merkle Root is intentionally kept — if the voter list hasn't changed,
     *         the admin does NOT need to call setMerkleRoot() again.
     *         BAL tokens held by this contract are also untouched.
     *         Can only be called when the election is NOT currently active.
     */
    function resetElection() external onlyAdmin {
        require(!isActive(), "Cannot reset while election is active");

        // Clear hasVoted and votedFor mappings for every address that voted.
        // We iterate the voters array because Solidity cannot clear a mapping directly.
        for (uint256 i = 0; i < voters.length; i++) {
            delete hasVoted[voters[i]];
            delete votedFor[voters[i]];
        }

        delete voters;     // Clear the voters list
        delete candidates; // Clear all candidates and their vote counts

        // Reset time window — admin must call configureElection() or startElectionNow() again
        electionStart      = 0;
        electionEnd        = 0;
        electionConfigured = false;

        // merkleRoot is intentionally NOT reset here
        emit ElectionReset();
    }

    // ════════════════════════════════════════════════════════════════════════
    //  VOTING FUNCTIONS
    // ════════════════════════════════════════════════════════════════════════

    /**
     * @notice Cast a direct vote for a specific candidate by their id.
     * @dev    Caller must be in the voter registry (proven via Merkle proof).
     *         The electionActive modifier ensures voting is only possible during the window.
     * @param _candidateId Index of the candidate in the candidates array
     * @param _proof       Merkle proof proving the caller is a registered voter
     */
    function vote(uint256 _candidateId, bytes32[] memory _proof) external electionActive {
        _validateVoter(_proof);                      // Check eligibility & prevent double vote
        _recordVote(msg.sender, _candidateId, false); // false = not anonymous
    }

    /**
     * @notice Cast an anonymous vote by submitting policy preferences instead of a candidate id.
     * @dev    The contract computes the closest candidate using Euclidean distance on-chain.
     *         The voter never explicitly states who they voted for —
     *         however, the VoteCast event still reveals the candidateId (partial anonymity only).
     * @param _voterOpinions Five policy scores [Economy, Security, Environment, Education, Healthcare]
     * @param _proof         Merkle proof proving the caller is a registered voter
     */
    function voteByProximity(uint256[5] memory _voterOpinions, bytes32[] memory _proof) external electionActive {
        _validateVoter(_proof);
        uint256 closestId = _findClosestCandidate(_voterOpinions); // Compute best match on-chain
        _recordVote(msg.sender, closestId, true);                  // true = anonymous (proximity)
    }

    // ════════════════════════════════════════════════════════════════════════
    //  INTERNAL HELPERS
    // ════════════════════════════════════════════════════════════════════════

    /**
     * @dev Verify that the caller is eligible to vote and hasn't voted yet.
     *      Computes the caller's leaf hash and runs the Merkle proof verification.
     */
    function _validateVoter(bytes32[] memory _proof) internal view {
        require(!hasVoted[msg.sender], "Already voted");

        // The leaf is the keccak256 hash of the voter's address.
        // This must match how the Merkle Tree was built off-chain.
        bytes32 leaf = keccak256(abi.encodePacked(msg.sender));
        require(_verify(_proof, leaf), "Not in voter list");
    }

    /**
     * @dev Record the vote, update state, and send the BAL reward.
     *      Separated from vote() and voteByProximity() to avoid code duplication.
     * @param _voter       Address casting the vote
     * @param _candidateId Which candidate receives the vote
     * @param _anonymous   Whether this was a proximity vote
     */
    function _recordVote(address _voter, uint256 _candidateId, bool _anonymous) internal {
        require(_candidateId < candidates.length, "Invalid candidate");

        hasVoted[_voter]  = true;
        votedFor[_voter]  = _candidateId + 1; // +1 so that 0 unambiguously means "not voted"
        voters.push(_voter);
        candidates[_candidateId].voteCount++;

        emit VoteCast(_voter, _candidateId, _anonymous);

        // Transfer 10 BAL reward to the voter.
        // Uses a conditional emit — if the transfer fails (e.g. contract ran out of BAL)
        // the vote is still recorded; only the reward is skipped silently.
        if (token.transfer(_voter, rewardAmount)) {
            emit RewardSent(_voter, rewardAmount);
        }
    }

    /**
     * @dev Find the candidate whose policy positions are closest to the voter's opinions.
     *      Uses squared Euclidean distance across all 5 topics.
     *
     *      Formula per candidate:
     *        dist = Σ (voterOpinion[i] - candidateOpinion[i])²   for i in 0..4
     *
     *      Squaring avoids dealing with square roots (no floats in Solidity).
     *      The candidate with the smallest total dist wins.
     *
     * @param _opinions Voter's five policy scores
     * @return bestId   Index of the closest-matching candidate
     */
    function _findClosestCandidate(uint256[5] memory _opinions) internal view returns (uint256 bestId) {
        uint256 bestDist = type(uint256).max; // Start with the largest possible distance

        for (uint256 i = 0; i < candidates.length; i++) {
            uint256 dist = 0;
            for (uint256 j = 0; j < 5; j++) {
                uint256 a    = _opinions[j];
                uint256 b    = candidates[i].opinions[j];
                // Use ternary to avoid underflow — Solidity uint256 cannot go negative
                uint256 diff = a > b ? a - b : b - a;
                dist += diff * diff; // Accumulate squared distance for this topic
            }
            if (dist < bestDist) {
                bestDist = dist;
                bestId   = i; // This candidate is currently the closest match
            }
        }
        // bestId now holds the index of the winning candidate
    }

    /**
     * @dev Standard Merkle proof verification.
     *      Reconstructs the root by repeatedly hashing the leaf with each proof element.
     *      Smaller hash always goes on the left to ensure a deterministic, order-independent tree.
     *
     * @param proof Sibling hashes from leaf to root (provided by the voter)
     * @param leaf  Hash of the voter's address
     * @return True if the reconstructed root matches the stored merkleRoot
     */
    function _verify(bytes32[] memory proof, bytes32 leaf) internal view returns (bool) {
        bytes32 computed = leaf;

        for (uint256 i = 0; i < proof.length; i++) {
            bytes32 el = proof[i];
            // Sort the pair before hashing to match the off-chain tree construction
            computed = computed < el
                ? keccak256(abi.encodePacked(computed, el))
                : keccak256(abi.encodePacked(el, computed));
        }

        return computed == merkleRoot; // Final hash must equal the stored root
    }

    // ════════════════════════════════════════════════════════════════════════
    //  VIEW FUNCTIONS  (read-only — no gas cost when called externally)
    // ════════════════════════════════════════════════════════════════════════

    /// @notice Returns true if the election is currently open for voting.
    function isActive() public view returns (bool) {
        return electionConfigured &&
               block.timestamp >= electionStart &&
               block.timestamp <= electionEnd;
    }

    /// @notice Returns true if the election window has passed (voting closed).
    function isEnded() public view returns (bool) {
        return electionConfigured && block.timestamp > electionEnd;
    }

    /// @notice Returns seconds remaining until the election closes (0 if not active).
    function timeRemaining() public view returns (uint256) {
        if (!isActive()) return 0;
        return electionEnd - block.timestamp;
    }

    /// @notice Returns the total number of registered candidates.
    function getCandidatesCount() public view returns (uint256) {
        return candidates.length;
    }

    /**
     * @notice Returns all data for a single candidate by their array index.
     * @dev    The frontend calls this in a loop from 0 to getCandidatesCount()-1
     *         to build the full candidate list.
     */
    function getCandidate(uint256 _index) public view returns (
        uint256 id,
        string memory name,
        string memory party,
        uint256 voteCount,
        uint256[5] memory opinions
    ) {
        Candidate memory c = candidates[_index];
        return (c.id, c.name, c.party, c.voteCount, c.opinions);
    }

    /**
     * @notice Returns all candidates sorted from most to fewest votes.
     * @dev    Sorts a copy of the index array using bubble sort — O(n²), acceptable
     *         for small candidate counts (typically < 20).
     *         Returns four parallel arrays (ids, names, parties, voteCounts).
     */
    function getRankedResults() public view returns (
        uint256[] memory ids,
        string[]  memory names,
        string[]  memory parties,
        uint256[] memory voteCounts
    ) {
        uint256 n = candidates.length;

        // Create an index array [0, 1, 2, ...] and sort it by voteCount descending.
        // We sort indices rather than copying the full struct array to save memory.
        uint256[] memory idx = new uint256[](n);
        for (uint256 i = 0; i < n; i++) idx[i] = i;

        // Bubble sort — swaps index pairs when left candidate has fewer votes than right
        for (uint256 i = 0; i < n; i++) {
            for (uint256 j = 0; j < n - i - 1; j++) {
                if (candidates[idx[j]].voteCount < candidates[idx[j + 1]].voteCount) {
                    (idx[j], idx[j + 1]) = (idx[j + 1], idx[j]);
                }
            }
        }

        // Build the four output arrays in sorted order
        ids        = new uint256[](n);
        names      = new string[](n);
        parties    = new string[](n);
        voteCounts = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            ids[i]        = candidates[idx[i]].id;
            names[i]      = candidates[idx[i]].name;
            parties[i]    = candidates[idx[i]].party;
            voteCounts[i] = candidates[idx[i]].voteCount;
        }
    }

    /**
     * @notice Returns the candidate with the most votes.
     * @dev    Can only be called after the election has ended.
     *         In case of a tie, the candidate with the lower array index wins.
     */
    function getWinner() public view returns (
        uint256 winnerId,
        string memory winnerName,
        string memory winnerParty,
        uint256 winnerVotes
    ) {
        require(isEnded(),             "Election not ended yet");
        require(candidates.length > 0, "No candidates");

        uint256 best = 0; // Start by assuming candidate 0 is the winner
        for (uint256 i = 1; i < candidates.length; i++) {
            if (candidates[i].voteCount > candidates[best].voteCount) best = i;
        }
        return (candidates[best].id, candidates[best].name, candidates[best].party, candidates[best].voteCount);
    }

    // ════════════════════════════════════════════════════════════════════════
    //  TEST / DEMO HELPER
    // ════════════════════════════════════════════════════════════════════════

    /**
     * @notice Generates a valid Merkle Root and proof for the calling address.
     * @dev    ⚠️  FOR DEMO / TESTING ONLY — should be removed before production deployment.
     *
     *         In a real election, the admin builds the Merkle Tree off-chain
     *         from the full voter list and only stores the root here.
     *         This function shortcuts that by creating a two-leaf tree:
     *           Leaf 1: keccak256(msg.sender)   ← the actual voter
     *           Leaf 2: keccak256(0xDEAD)        ← a dummy address to form a valid tree
     *
     *         The root is computed as: keccak256(sort(leaf1, leaf2))
     *         The proof returned is just [leafDummy] — enough to reconstruct the root.
     *
     *         Security risk: Any address can call this to get a valid proof for themselves,
     *         effectively bypassing the voter registry concept.
     *
     * @return root  The Merkle Root for a 2-leaf tree containing msg.sender and 0xDEAD
     * @return proof Single-element proof array needed by vote() and voteByProximity()
     */
    function getTestRootAndProof() public view returns (bytes32 root, bytes32[] memory proof) {
        bytes32 leafUser  = keccak256(abi.encodePacked(msg.sender));
        bytes32 leafDummy = keccak256(abi.encodePacked(address(0xDEAD)));

        proof    = new bytes32[](1);
        proof[0] = leafDummy; // The only sibling needed to reconstruct the root

        // Sort leaves before hashing — same rule used in _verify()
        root = leafUser < leafDummy
            ? keccak256(abi.encodePacked(leafUser, leafDummy))
            : keccak256(abi.encodePacked(leafDummy, leafUser));
    }
}