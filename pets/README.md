# Getipa 桌宠素材包

Getipa 内部桌宠的远程下载素材包。App 本体不内置素材，用户在设置中选择桌宠时才按需下载对应 zip 到本地缓存。

- 总清单：`pets.json` v2（中文名/英文名/作品名/厂商来源/分类/标签/授权/作者/图集版本/推荐权重/预览图/包大小/版本/下载地址；App 桌宠商店按分类/搜索/筛选/排序展示，旧版 App 忽略新字段）
- 图集包（`type:"atlas"`）：`spritesheet.webp` 图集（192×208 单元格，v1 8×9 / v2 8×11）+ `pet.json` 元数据 + `preview.png` + `LICENSE.txt` 署名
- 状态映射：待机 idle / 拖动 failed / 吸边 waiting / 点按 waving / 有更新 review / 下载中 running / 完成 jumping / 睡觉 idle 慢速

## 形象（三套）

- **Bella**（默认）、**守护者 Calian**：来自 [senyo888/codex-pets](https://github.com/senyo888/codex-pets)，授权 CC BY 4.0，署名见包内 LICENSE.txt 与清单 credit。
- **鲸鱼娘**：来自 [rullerzhou-afk/clawd-on-desk](https://github.com/rullerzhou-afk/clawd-on-desk) 鲸鱼娘主题（鹿鹿制作，原始素材署名 ZipZipPipe、上善无形，上游 [Neko3000/deepseek-whalechan](https://github.com/Neko3000/deepseek-whalechan)），授权 **CC BY-NC-SA 4.0，非商业使用**；本包为逐动作抽帧、统一裁切缩放、重排 v1 图集的改编版，以相同协议发布，改动与署名见包内 LICENSE.txt。非官方同人作品，与 DeepSeek 无关联、未获背书。
- 原龙女四套（桃桃/焰焰/芽芽/幽幽）与鲸鱼娘饭饭已下架，清单不再提供；已下载用户的本地素材保留不强制删除。
- **AI娘分类（9 只）**：鲸鱼娘、GPT娘v1/v2、Claude娘、Gemini娘、GLM娘、Grok娘、Kimi娘、Qwen娘，来源与授权见清单 credit（CC BY-NC-SA 4.0 / MIT）。
- **动漫/游戏/吉祥物/动物（legeling 库）**：初音未来·海色、芙莉莲、流萤、芙宁娜、后藤独、八重神子、栗子馒头、塑心阿尔图罗、元宝、暖阳金毛、Lulu 露露、榴宝，来自 [legeling/awesome-codex-pet](https://github.com/legeling/awesome-codex-pet)，素材 **CC BY-NC 4.0**（署名、非商业），作者见清单 author 字段与包内 LICENSE.txt；底层角色 IP 属原权利方，非官方同人。
- **原创（senyo888）**：Bella、Calian 及小火狐/小芽/飘飘/金龙奥雷欧/绯红/以太之翼/口袋圣诞老人/以太核心/以太小匠/以太咬咬，来自 [senyo888/codex-pets](https://github.com/senyo888/codex-pets)，**CC BY 4.0**。
