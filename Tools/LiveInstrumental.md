# 播放去人聲

在「正在播放」畫面中，播放控制下方的麥克風圖示也能切換去人聲。這個按鈕與設定頁共用目前的模式和開關狀態。

此功能需要 iOS 16 以上，以及包含新版 Pixie 音訊模組的 EeveeSpotify IPA。相容的 Spotify 建置版本由 Pixie 封裝流程決定，目前為 9.2.0 與 9.2.2。開啟 **EeveeSpotify 設定 → 播放去人聲**，選擇處理模式再打開開關。即時模式無額外緩衝，會抑制置於立體聲中央的人聲與樂器，部分人聲可能保留。AI 模式需要 HQ 4 模型。離開設定頁後，效果持續作用於這支 iPhone 上的播放。App 會記住模式與開關。使用 GitHub Actions 的 **Build IPA (PATCHED)** 時，可勾選 **uvr_hq4** 隨 IPA 內建模型，安裝後可直接開啟。

在已安裝 Xcode 與 Python 3.12 的 Mac 上執行 `bash Tools/prepare-hq4-model.sh /path/to/output`。轉換程式會驗證 HQ 4 權重的 SHA-256、Core ML 輸入輸出格式，以及轉換後的輸出與 ONNX 模型的一致性。可將產生的 `InstHQ4.mlpackage` 傳至 iPhone 後從「檔案」匯入。也可在簽署 IPA 前將 `InstHQ4.mlmodelc` 放在 `Payload/Spotify.app/`，使 app 開啟時自動找到模型。模型轉換沿用 [Music-MelBand-iOS](https://github.com/anton86511/Music-MelBand-iOS/tree/15902924b33122a1f9ba9d3c9f622850666d529e) 的流程。

HQ 4 以約 5.9 秒的視窗推論，播放保留約 8 秒緩衝。切歌或拖動進度會重新緩衝，切換前仍在緩衝區內的尾段會被清掉。關閉去人聲會回到播放器當前進度。推論暫時失敗、錯過播放時限或裝置過熱時，會先對同一位置的緩衝音訊進行中央人聲抑制，直到 AI 伴奏可用。支援此裝置上 44.1 kHz 或 48 kHz 的立體聲 PCM。

選擇 AI 去人聲後，可在「AI 運算模式」選擇以下設定。先關閉去人聲，選好模式後再開啟，App 會記住所選模式。

| 運算模式 | 前景 | 鎖屏或背景 |
| --- | --- | --- |
| 僅 CPU | 用 CPU 執行 AI 推論 | 持續用 CPU 執行 AI 推論 |
| GPU 優先 | 允許 Core ML 使用 GPU，部分運算仍可能由 CPU 執行 | 暫時使用中央人聲抑制 |
| CPU＋GPU（預設） | 允許 Core ML 使用 CPU 與 GPU，加速推論失敗時以純 CPU 重試 | 用 CPU 繼續 AI 去人聲 |

## Mel-Band RoFormer Core ML（2 秒）

在 iOS 18 以上的「播放去人聲」設定選擇 Mel-Band RoFormer。每次推論使用 2 秒的立體聲音訊，視窗每 1.8 秒向前移動，重疊區交叉淡化。播放緩衝為 5.5 秒，歌詞時間會依實際緩衝偏移。啟用時先預熱模型。推論暫時跟不上時會淡入中央人聲抑制，等累積至少 350 毫秒連續 AI 伴奏後再淡回。需要無額外緩衝時，可選擇原本的即時模式。

使用 Build IPA (PATCHED) 的 Mel-Band RoFormer 選項時，IPA 同時保留 HQ 4 模型。若要手動匯入，選擇 Mel-Band RoFormer 後匯入 MelBandRoFormer2s.mlpackage。Core ML 以 CPU 或 CPU＋GPU 執行。GPU 優先與混合模式會依前景狀態切換，混合模式在背景使用 CPU。

模型權重為 Kimberley Jensen 的 Mel-Band RoFormer Vocal。Core ML 匯出使用 Daisuke Majima 的 BSD-3-Clause 頻譜分離核心。
