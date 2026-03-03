// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/**
 * @title BalToken
 * @dev ERC-20 token used as a voting reward in the Election DApp.
 *      Every voter who casts a valid vote receives 10 BAL automatically.
 *      Symbol: BAL | Decimals: 18
 *
 *      Deployment order:
 *        1. Deploy BalToken  → get its address
 *        2. Deploy Election(balTokenAddress)
 *        3. Transfer the entire BAL supply to the Election contract
 *           so it can pay out rewards automatically.
 */
contract BalToken {

    // ── Token Metadata ───────────────────────────────────────────────────────
    // These public variables are readable by anyone on-chain and by the frontend.

    string public name     = "BalToken"; // Full token name
    string public symbol   = "BAL";      // Short ticker symbol shown in wallets
    uint8  public decimals = 18;         // Standard ERC-20: 1 BAL = 10^18 smallest units (like ETH/Wei)
    uint256 public totalSupply;          // Total number of tokens ever created (set once in constructor)

    address public owner; // The address that deployed this contract (the admin)

    // ── Balances & Allowances ────────────────────────────────────────────────

    // Maps each address to its token balance
    // e.g. balanceOf[0xABC...] = 10_000_000_000_000_000_000  (= 10 BAL)
    mapping(address => uint256) public balanceOf;

    // ERC-20 allowance mechanism:
    // allowance[owner][spender] = how many tokens `spender` is allowed to send on behalf of `owner`
    // Used by transferFrom() — e.g. the Election contract spending on the voter's behalf
    mapping(address => mapping(address => uint256)) public allowance;

    // ── Events ───────────────────────────────────────────────────────────────
    // Events are logged to the blockchain and can be read by the frontend or block explorers.

    event Transfer(address indexed from, address indexed to, uint256 value);     // Emitted on every token movement
    event Approval(address indexed owner, address indexed spender, uint256 value); // Emitted when allowance is set
    event Mint(address indexed to, uint256 value);                               // Emitted if new tokens are minted (currently unused)

    // ── Access Control ───────────────────────────────────────────────────────

    // Modifier: blocks any function call that doesn't come from the deployer address
    modifier onlyOwner() {
        require(msg.sender == owner, "Not owner");
        _; // Continue executing the function body after the check
    }

    // ── Constructor ──────────────────────────────────────────────────────────

    constructor() {
        owner = msg.sender; // Whoever deploys this contract becomes the owner

        // Mint 1,000,000 BAL to the deployer.
        // In our setup, the deployer immediately transfers this supply to the
        // Election contract so it can reward voters automatically.
        // "10 ** 18" converts 1,000,000 whole tokens into the smallest unit (Wei-equivalent).
        uint256 initial = 1_000_000 * 10 ** uint256(decimals);

        totalSupply          = initial;
        balanceOf[msg.sender] = initial; // Credit full supply to deployer

        // Emitting Transfer from address(0) is the ERC-20 convention for "tokens were minted"
        emit Transfer(address(0), msg.sender, initial);
    }

    // ── ERC-20 Functions ─────────────────────────────────────────────────────

    /**
     * @notice Send tokens directly from your own wallet to another address.
     * @dev    Called by the Election contract to pay the 10 BAL reward to a voter.
     * @param _to    Recipient address (must not be zero/burn address)
     * @param _value Amount in smallest units (10 BAL = 10 * 10^18)
     */
    function transfer(address _to, uint256 _value) public returns (bool) {
        require(balanceOf[msg.sender] >= _value, "Insufficient balance"); // Sender must have enough tokens
        require(_to != address(0), "Zero address");                       // Prevent accidental token burn

        balanceOf[msg.sender] -= _value; // Deduct from sender
        balanceOf[_to]        += _value; // Credit to recipient

        emit Transfer(msg.sender, _to, _value); // Log the transfer on-chain
        return true;
    }

    /**
     * @notice Authorize a third-party address to spend tokens on your behalf.
     * @dev    Part of ERC-20 standard. Not used in our Election flow, but required
     *         for full ERC-20 compatibility (e.g. DEX integration, wallets).
     * @param _spender Address being granted permission
     * @param _value   Maximum amount they are allowed to spend
     */
    function approve(address _spender, uint256 _value) public returns (bool) {
        allowance[msg.sender][_spender] = _value; // Set the spending limit

        emit Approval(msg.sender, _spender, _value); // Log the approval on-chain
        return true;
    }

    /**
     * @notice Transfer tokens from one address to another using a pre-approved allowance.
     * @dev    The caller (msg.sender) must have been approved by `_from` via approve().
     *         Allowance is reduced by the transferred amount to prevent double-spending.
     * @param _from  Address whose tokens are being spent
     * @param _to    Recipient address
     * @param _value Amount to transfer
     */
    function transferFrom(address _from, address _to, uint256 _value) public returns (bool) {
        require(balanceOf[_from]             >= _value, "Insufficient balance"); // Source must have enough tokens
        require(allowance[_from][msg.sender] >= _value, "Allowance exceeded");  // Caller must be approved for this amount
        require(_to != address(0), "Zero address");                              // Prevent accidental burn

        balanceOf[_from]              -= _value; // Deduct from source
        balanceOf[_to]                += _value; // Credit to recipient
        allowance[_from][msg.sender]  -= _value; // Reduce the used allowance

        emit Transfer(_from, _to, _value);
        return true;
    }
}
