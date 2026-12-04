# LiteScribe

[English](README.md) | **繁體中文**

在 Mac 上錄下課堂、會議或自己的口述，**在本機**用 Whisper 轉成文字，每段錄音都成為一則可以閱讀、修正、註解和翻譯的筆記，介面安靜好用、像 Notion 一樣。聲音和文字都不會離開你的電腦。

## 功能

**錄音**
- 按錄音鍵（或全域快捷鍵，預設 ⌥ \`），**迷你錄音器**就會跳出來：一個小小的浮動面板，有計時、即時音量、**暫停／繼續**、停止並儲存。隨時可以隱藏，錄音會繼續；打開它本身不會自動開始錄音。
- 一按停止就存檔，轉錄在背景進行，可以馬上錄下一段。

**轉錄**
- Whisper 在本機執行。語言**自動偵測**（中文或英文語音都會照原樣保留兩種語言；其他語言照偵測結果轉錄）。預設針對**中英夾雜**的課堂調校，內建經過測試的提示詞，輸出**繁體中文**。
- 在「設定 → 語音模型」選擇、下載、切換和刪除語音模型，並顯示佔用空間。

**閱讀與編輯**
- 左邊是筆記清單（依日期分組，⌘K 搜尋），右邊是打開的筆記：置中、好讀的文字欄，可調整字級（⌘+ / ⌘− / ⌘0），底部顯示字數。全螢幕也好用。
- **尋找與取代**（⌘F / ⌥⌘F），會標出所有符合的地方，「全部取代」可以復原；還有一鍵整理（繁簡轉換、中英文間距、分段）。
- 邊聽邊修：播放／暫停、±5 秒、拖曳進度、0.75–1.5 倍速。
- **我的筆記**：一行輸入框，寫重點、問題或待辦時會自動長高。

**翻譯**
- 使用 macOS 內建的本機翻譯（免費、不需要 API key，macOS 15 以上）。來源語言逐句自動偵測，**中英夾雜的逐字稿會完整翻譯**。有翻譯和並排兩種檢視，翻譯可以編輯。

**整理**
- 編輯模式（Apple 的交互方式）：先勾選筆記再刪除。刪除後可以在提示中**復原**；Markdown 檔會移到垃圾桶。
- 每則筆記也會存成 `.md` 檔，放在筆記資料夾（預設 `~/Documents/LiteScribe`），可以用 Obsidian、Bear、Typora 或任何編輯器開啟。
- 匯入音檔（mp3、m4a、wav…）、`.txt` 逐字稿或整個資料夾（⌘O 或直接拖進來）。同名的音檔和 `.txt` 會合併成一則筆記。
- 英文與繁體中文介面；淺色（預設）、深色或跟隨系統。

> 筆記內容以 LiteScribe 為準：直接修改 `.md` 檔的內容不會被讀回，下次在 App 裡編輯或重新轉錄該筆記時會被覆蓋。

## 安裝

需要 Apple Silicon（M1 以上）和 macOS 14 以上（翻譯功能需要 macOS 15）。在「終端機」貼上：

```sh
curl -fsSL https://raw.githubusercontent.com/Gary0302/LiteScribe/main/install.sh | zsh
```

或從最新版本下載 **LiteScribe.dmg**，把 App 拖進「應用程式」。這個 App 沒有經過 Apple 公證，第一次開啟時 macOS 會阻擋：到「系統設定 → 隱私權與安全性」按「**強制打開**」。用終端機安裝則不會遇到這個步驟。

第一次開啟時，簡短的引導會請你允許麥克風並下載語音模型：建議選 **Whisper V3 Large**（1.6 GB）。在實測中，它在長錄音裡保留英文段落的表現比小模型好，而且在 Apple Silicon 上速度差不多（約 20 倍速）。下載完就能完全離線使用。

## 編譯

需要 Xcode 16.2 以上、cmake、Homebrew 的 `libomp` 和 rustup（專案用 `rust-toolchain.toml` 固定 Rust 版本，會自動下載，不影響你的預設版本）。

```sh
git submodule update --init --recursive
./run.sh            # Debug 版：編譯並執行
./run.sh build      # 只編譯
./package.sh        # 產生發佈用的 dist/LiteScribe.dmg 與 dist/LiteScribe.zip
```

為了能用 Xcode 16.2（Swift 6.0）編譯，套件版本固定在 GRDB 7.8.0、KeyboardShortcuts 2.3.0、FluidAudio 0.15.6。

## 授權

MIT，見 [LICENSE](LICENSE)。LiteScribe 以 [OpenSuperWhisper](https://github.com/Starmel/OpenSuperWhisper)（MIT）為起點；第三方授權聲明在「設定 → 開放原始碼授權」。
