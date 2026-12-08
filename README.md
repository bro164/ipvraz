# IVRClone (этап 1: SteamVR по Wi-Fi, 3DoF)

1. Залей папку в новый репозиторий GitHub → вкладка Actions → дождись зелёной сборки `build`.
2. Из Artifacts скачай `ivrclone-driver` (папка `ivrclone`) и `IVRClone-ipa` (`IVRClone.ipa`).
3. ПК: положи папку `ivrclone` в `...\Steam\steamapps\common\SteamVR\drivers\`.
   В `...\Steam\config\steamvr.vrsettings` в секции `"steamvr"` добавь:
   `"requireHmd": false, "forcedDriver": "ivrclone", "activateMultipleDrivers": true`
   Разреши в брандмауэре Windows UDP-порт 9944 (частная сеть).
4. iPhone: установи `IVRClone.ipa` через SideStore, разреши «Локальная сеть».
5. Запусти SteamVR, в приложении введи IP ПК → Старт. Двойной тап — центровка, тройной — выход.
