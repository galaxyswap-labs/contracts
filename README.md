# GalaxySwap

A blockchain project featuring the SoloVault smart contract system with multiple integrated modules.

## Project Structure

```
contracts/
├── SoloVault/
│   ├── SoloVault.sol                 # Main vault contract
│   ├── interfaces/                   # Interface definitions
│   │   ├── IAAVE.sol
│   │   ├── IAccessControl.sol
│   │   ├── ISoloVault.sol
│   │   ├── ITokenManager.sol
│   │   ├── ITreasury.sol
│   │   └── IUniSwapV3.sol
│   ├── modules/                      # Implementation modules
│   │   ├── AAVEModule.sol
│   │   ├── AccessControlModule.sol
│   │   ├── TokenManagerModule.sol
│   │   ├── TreasuryModule.sol
│   │   ├── UniSwapV3Module.sol
│   │   └── UniSwapV4Module.sol
│   ├── libraries/                    # Utility libraries
│   │   └── TreasuryMath.sol
│   ├── mocks/                        # Mock contracts for testing
│   │   └── MockERC20.sol
│   └── security/                     # Security-related files
```

## Getting Started

### Prerequisites
- Node.js (v14+)
- Hardhat
- Solidity (v0.8+)

### Installation

```bash
npm install
```

### Compilation

```bash
npx hardhat compile
```

### Testing

```bash
npx hardhat test
```

### Deployment

```bash
npx hardhat run scripts/deploy.js --network <network-name>
```

## Features

- **SoloVault**: Main vault contract for managing assets
- **AAVE Integration**: AAVE module for lending/borrowing
- **Uniswap Integration**: UniSwap V3 and V4 module support
- **Token Management**: TokenManager module for token operations
- **Access Control**: Role-based access control system
- **Treasury**: Treasury management with mathematical utilities

## License

MIT
