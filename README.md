# ReachDeck

在 iOS 16（roothide）的便捷访问区域里显示一摞小卡片：常用 App、快捷开关、隐私指示（相机 / 麦克风）、正在播放、剪贴板历史。

## 使用
- 下拉进入便捷访问即可看到卡片；开启两张及以上时叠成一摞，在卡片上左右滑动切换（也可以点左上角胶囊），右侧圆点表示位置。
- 设置在「设置 › ReachDeck」：每张卡片单独开关，卡片顺序可拖动调整，外观可选毛玻璃或纯色，可调不透明度、圆角、描边、紧凑布局。
- 关闭「启用 ReachDeck」后，便捷访问恢复系统原样。

## 隐私
剪贴板历史只保存在内存里（最多 20 条，图片最多 3 张），不写入磁盘；带 ConcealedType / TransientType 标记的内容（密码管理器）不会记录。

## 构建
GitHub Actions（macOS 15 · Xcode 16.4 · roothide Theos · iPhoneOS16.5 SDK）。依赖 mobilesubstrate、preferenceloader。
