// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

interface IReputationSystem {
    function updateReputation(address user, bool correct) external;
    function getReputation(address user) external view returns (uint256);
}

/**
 * @title WorldCupBetting
 * @notice Assessment entrypoint: replace stub bodies with a full prediction market until
 *         `test/WorldCupBetting.assessment.test.ts` passes. Out-of-the-box, every call reverts so
 *         the assessment suite is red until you implement behavior.
 * @dev Optional behavioral reference in-repo: `PredictionMarket.sol` (do not modify that file
 *      unless your interview allows it). Instructors can run tests against the reference by
 *      setting `WORLD_CUP_ASSESSMENT_SOLUTION=1` when executing Hardhat (see `assessment/instructions.md`).
 */
contract WorldCupBetting is ReentrancyGuard, Ownable {
    using SafeERC20 for IERC20;

    enum MarketStatus {
        Open,
        Closed,
        Resolved,
        Cancelled
    }

    struct Market {
        uint256 id;
        string question;
        string description;
        string[] outcomes;
        uint256 resolutionTime;
        address arbitrator;
        address creator;
        uint256 createdAt;
        MarketStatus status;
        uint256 winningOutcome;
        address tokenAddress;
        uint256 totalVolume;
    }

    struct Bet {
        uint256 id;
        address bettor;
        uint256 marketId;
        uint256 outcomeIndex;
        uint256 amount;
        uint256 shares;
        uint256 timestamp;
        bool claimed;
    }

    IReputationSystem public reputationSystem;

    uint256 public marketCount;
    uint256 public betCount;

    mapping(uint256 id => Market market) public markets;
    mapping(uint256 marketId => Bet) public bets;
    mapping(address user => uint256[] bets) public userBets;
    mapping(uint256 marketId => uint256[] bets) public marketBets;
    mapping(uint256 marketId => mapping(uint256 outcomeIndex => uint256)) public outcomePools;
    mapping(uint256 marketId => mapping(uint256 outcomeIndex => uint256)) public outcomeShares;

    mapping(uint256 => bool) public listedPositions;
    mapping(uint256 => uint256) public positionPrices;

    mapping(address token => uint256 feeAvail) public feesAvailable;

    modifier onlyArbitrator(uint256 id) {
        require(msg.sender == markets[id].arbitrator, "Only arbitrator");
        _;
    }

    constructor(address _reputationSystem) Ownable(msg.sender) {
        reputationSystem = IReputationSystem(_reputationSystem);
    }

    function _candidateStub() internal pure {
        revert("WorldCupBetting: candidate implementation required");
    }

    function createMarket(
        string memory _question,
        string memory _description,
        string[] memory _outcomes,
        uint256 _resolutionTime,
        address _arbitrator,
        address _tokenAddress
    ) external returns (uint256 id) {
        require(_resolutionTime > block.timestamp);
        require(_arbitrator != address(0), "Invalid arbitrator");
        require(_outcomes.length <= 10);

        marketCount += 1;

        Market memory m = Market({
            id: marketCount,
            question: _question,
            description: _description,
            outcomes: _outcomes,
            resolutionTime: _resolutionTime,
            arbitrator: _arbitrator,
            creator: msg.sender,
            createdAt: block.timestamp,
            status: MarketStatus.Open,
            winningOutcome: 0,
            tokenAddress: _tokenAddress,
            totalVolume: 0
        });

        markets[marketCount] = m;
        id = marketCount;
    }

    function placeBet(uint256 id, uint256 outcome, uint256 amount, uint256 minShares)
        external
        payable
        nonReentrant
        returns (uint256 betId)
    {
        require(id != 0, "Invalid market");
        Market storage m = markets[id];

        require(amount > 0, "Amount must be > 0");
        require(m.status == MarketStatus.Open, "Market not open");
        require(block.timestamp < m.resolutionTime, "Market closed");
        require(outcome < m.outcomes.length, "Invalid outcome");

        // tokenAddress == address(0) means native ETH
        if (m.tokenAddress == address(0)) {
            require(msg.value == amount, "Incorrect ETH amount");
        } else {
            IERC20(m.tokenAddress).safeTransferFrom(msg.sender, address(this), amount);
        }

        uint256 shares = calculateShares(id, outcome, amount);
        // Slippage check
        require(shares >= minShares, "Slippage exceeded");

        betCount++;
        Bet storage bet = bets[betCount];
        bet.id = betCount;
        bet.bettor = msg.sender;
        bet.marketId = id;
        bet.outcomeIndex = outcome;
        bet.amount = amount;
        bet.shares = shares;
        bet.timestamp = block.timestamp;

        m.totalVolume += amount;
        outcomePools[id][outcome] += amount;
        outcomeShares[id][outcome] += shares;

        userBets[msg.sender].push(betCount);
        marketBets[id].push(betCount);

        betId = betCount;
    }

    function resolveMarket(uint256 id, uint256 _winningOutcome) external onlyArbitrator(id) {
        Market storage m = markets[id];

        require(m.status == MarketStatus.Open, "Market not open");
        require(block.timestamp >= m.resolutionTime, "Too early");
        require(_winningOutcome < m.outcomes.length, "Invalid outcome");

        m.status = MarketStatus.Resolved;
        m.winningOutcome = _winningOutcome;
    }

    function claimWinnings(uint256 betId) external nonReentrant {
        Bet storage bet = bets[betId];
        Market storage market = markets[bet.marketId];

        require(msg.sender == bet.bettor, "Not your bet");
        require(!bet.claimed, "Already claimed");
        require(market.status == MarketStatus.Resolved, "Market not resolved");

        if (bet.outcomeIndex == market.winningOutcome) {
            bet.claimed = true;

            uint256 totalWinningShares = outcomeShares[bet.marketId][market.winningOutcome];
            uint256 totalPool = getTotalPool(bet.marketId);

            uint256 payout = (bet.shares * totalPool) / totalWinningShares;
            uint256 fee = (payout * 2) / 100;
            uint256 netPayout = payout - fee;
            feesAvailable[market.tokenAddress] += fee;

            reputationSystem.updateReputation(msg.sender, true);

            if (market.tokenAddress == address(0)) {
                (bool success,) = payable(msg.sender).call{value: netPayout}("");
                require(success, "ETH transfer failed");
            } else {
                IERC20(market.tokenAddress).safeTransfer(msg.sender, netPayout);
            }
        } else {
            bet.claimed = true;
            reputationSystem.updateReputation(msg.sender, false);
        }
    }

    function listPosition(uint256 betId, uint256 price) external {
        Bet storage bet = bets[betId];
        require(msg.sender == bet.bettor, "Not your bet");
        require(!bet.claimed, "Bet already claimed");
        require(markets[bet.marketId].status == MarketStatus.Open, "Market not open");

        listedPositions[betId] = true;
        positionPrices[betId] = price;
    }

    function cancelListing(uint256 betId) external {
        Bet storage bet = bets[betId];
        require(msg.sender == bet.bettor, "Not your bet");
        require(listedPositions[betId], "Not listed");

        listedPositions[betId] = false;
        positionPrices[betId] = 0;
    }

    function buyPosition(uint256 betId) external payable nonReentrant {
        require(listedPositions[betId], "Position not for sale");

        Bet storage bet = bets[betId];
        Market storage m = markets[bet.marketId];
        address seller = bet.bettor;
        uint256 price = positionPrices[betId];

        // Update ownership
        bet.bettor = msg.sender;
        userBets[msg.sender].push(betId);

        listedPositions[betId] = false;
        positionPrices[betId] = 0;

        if (m.tokenAddress == address(0)) {
            require(msg.value >= price, "Insufficient ETH");
            (bool success,) = payable(seller).call{value: price}("");
            require(success, "ETH transfer failed");

            // Refund excess
            if (msg.value > price) {
                (bool refundSuccess,) = payable(msg.sender).call{value: msg.value - price}("");
                require(refundSuccess, "Refund failed");
            }
        } else {
            require(msg.value == 0, "Do not send ETH for ERC20 market");
            IERC20(m.tokenAddress).safeTransferFrom(msg.sender, seller, price);
        }
    }

    function withdrawFees(address token) external onlyOwner nonReentrant {
        uint256 fees = feesAvailable[token];
        require(fees > 0, "No fees to withdraw");

        feesAvailable[token] = 0;

        if (token == address(0)) {
            (bool success,) = payable(owner()).call{value: fees}("");
            require(success, "ETH transfer failed");
        } else {
            IERC20(token).safeTransfer(owner(), fees);
        }
    }

    function getAvailableFees(address token) external view returns (uint256) {
        return feesAvailable[token];
    }

    function calculateShares(uint256 _marketId, uint256 _outcomeIndex, uint256 _amount) public view returns (uint256) {
        uint256 currentPool = outcomePools[_marketId][_outcomeIndex];
        if (currentPool == 0) return _amount * 100;

        uint256 totalPool = getTotalPool(_marketId);
        uint256 newPool = currentPool + _amount;

        return (_amount * 100 * totalPool) / (newPool * currentPool);
    }

    function getPrice(uint256 id, uint256 outcome) public view returns (uint256) {
        uint256 pool = outcomePools[id][outcome];
        uint256 total = getTotalPool(id);

        if (total == 0) return 50;
        return (pool * 100) / total;
    }

    function getTotalPool(uint256 _id) public view returns (uint256) {
        Market storage m = markets[_id];
        uint256 total = 0;
        for (uint256 i = 0; i < m.outcomes.length; i++) {
            total += outcomePools[_id][i];
        }
        return total;
    }

    function getUserBets(address user) external view returns (uint256[] memory) {
        return userBets[user];
    }

    function getMarketBets(uint256 id) external view returns (uint256[] memory) {
        return marketBets[id];
    }

    function getMarket(uint256 id)
        external
        view
        returns (
            uint256,
            string memory,
            string memory,
            string[] memory,
            uint256,
            address,
            address,
            MarketStatus,
            uint256,
            address
        )
    {
        Market storage m = markets[id];
        return (
            id,
            m.question,
            m.description,
            m.outcomes,
            m.resolutionTime,
            m.arbitrator,
            m.creator,
            m.status,
            m.totalVolume,
            m.tokenAddress
        );
    }
}
