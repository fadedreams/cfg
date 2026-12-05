without update
```bash
bash <(curl -fsSL "https://raw.githubusercontent.com/fadedreams/cfg/refs/heads/main/f.sh?$(date +%s)") && source ~/.bashrc
```
with update
```bash
bash <(curl -fsSL "https://raw.githubusercontent.com/fadedreams/cfg/refs/heads/main/i.sh?$(date +%s)") && source ~/.bashrc
```
without update
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/fadedreams/cfg/refs/heads/main/b.sh)
bash <(curl -fsSL "https://raw.githubusercontent.com/fadedreams/cfg/refs/heads/main/b.sh?$(date +%s)")
```
