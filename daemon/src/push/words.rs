//! The push texts in every language the app speaks, the same languages as its interface. A new
//! language goes into `Lang` and into every phrase; a new phrase gets every language.

/// A language the app speaks, as the phone names it in `PushTarget.language` (the app's
/// `Bundle.main.preferredLocalizations`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Lang {
    En,
    Ar,
    De,
    Es,
    Fr,
    Hi,
    Id,
    It,
    Ja,
    Ko,
    Nl,
    Pl,
    PtBr,
    Ru,
    Tr,
    Uk,
    ZhHans,
    ZhHant,
}

impl Lang {
    pub const ALL: [Lang; 18] = [
        Lang::En,
        Lang::Ar,
        Lang::De,
        Lang::Es,
        Lang::Fr,
        Lang::Hi,
        Lang::Id,
        Lang::It,
        Lang::Ja,
        Lang::Ko,
        Lang::Nl,
        Lang::Pl,
        Lang::PtBr,
        Lang::Ru,
        Lang::Tr,
        Lang::Uk,
        Lang::ZhHans,
        Lang::ZhHant,
    ];

    /// The language of a phone that names `code` ("ru", "pt-BR", "zh-Hans", or a locale such as
    /// "de_AT"); English for none, or for a language the app doesn't speak.
    pub fn of(code: Option<&str>) -> Lang {
        let Some(code) = code else { return Lang::En };
        let code = code.replace('_', "-").to_ascii_lowercase();
        let language = code.split('-').next().unwrap_or_default();
        match language {
            "zh" if ["hant", "tw", "hk", "mo"].iter().any(|t| code.split('-').any(|part| part == *t)) => Lang::ZhHant,
            "zh" => Lang::ZhHans,
            "pt" => Lang::PtBr,
            "en" => Lang::En,
            "ar" => Lang::Ar,
            "de" => Lang::De,
            "es" => Lang::Es,
            "fr" => Lang::Fr,
            "hi" => Lang::Hi,
            "id" => Lang::Id,
            "it" => Lang::It,
            "ja" => Lang::Ja,
            "ko" => Lang::Ko,
            "nl" => Lang::Nl,
            "pl" => Lang::Pl,
            "ru" => Lang::Ru,
            "tr" => Lang::Tr,
            "uk" => Lang::Uk,
            _ => Lang::En,
        }
    }
}

/// What a push says; `{}` in a phrase's text is where its value goes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Phrase {
    /// The test push from a Mac.
    TestMac,
    /// The test push from a server.
    TestServer,
    /// Claude's question.
    Asks,
    /// A plan to approve.
    PlanWaits,
    /// A command to allow.
    AllowCommand,
    /// An edit to allow: the file's name.
    AllowEdit,
    /// A page to allow opening.
    AllowOpening,
    /// Any other tool to allow.
    AllowTool,
    /// A turn ended without words.
    Done,
    /// A turn ended: Claude's question, recap or last words.
    DoneWith,
    /// A turn stopped by the subscription's limit.
    LimitRanOut,
    /// A turn stopped because Claude on the Mac isn't signed in.
    SignedOutMac,
    /// A turn stopped because Claude on the server isn't signed in.
    SignedOutServer,
    /// A turn stopped by an error.
    Error,
    /// A turn stopped by an error: its first line.
    ErrorWith,
}

impl Phrase {
    pub fn text(self, lang: Lang) -> &'static str {
        match self {
            Phrase::TestMac => match lang {
                Lang::En => "Notifications from this Mac work",
                Lang::Ar => "الإشعارات من جهاز Mac هذا تعمل",
                Lang::De => "Mitteilungen von diesem Mac funktionieren",
                Lang::Es => "Las notificaciones de este Mac funcionan",
                Lang::Fr => "Les notifications de ce Mac fonctionnent",
                Lang::Hi => "इस Mac से सूचनाएँ काम कर रही हैं",
                Lang::Id => "Pemberitahuan dari Mac ini berfungsi",
                Lang::It => "Le notifiche da questo Mac funzionano",
                Lang::Ja => "このMacからの通知は正常に届いています",
                Lang::Ko => "이 Mac에서 보낸 알림이 정상적으로 작동합니다",
                Lang::Nl => "Meldingen van deze Mac werken",
                Lang::Pl => "Powiadomienia z tego Maca działają",
                Lang::PtBr => "As notificações deste Mac funcionam",
                Lang::Ru => "Уведомления с этого Mac доходят",
                Lang::Tr => "Bu Mac'ten gelen bildirimler çalışıyor",
                Lang::Uk => "Сповіщення з цього Mac надходять",
                Lang::ZhHans => "来自这台Mac的通知正常",
                Lang::ZhHant => "來自這台Mac的通知正常運作",
            },
            Phrase::TestServer => match lang {
                Lang::En => "Notifications from this server work",
                Lang::Ar => "الإشعارات من هذا الخادم تعمل",
                Lang::De => "Mitteilungen von diesem Server funktionieren",
                Lang::Es => "Las notificaciones de este servidor funcionan",
                Lang::Fr => "Les notifications de ce serveur fonctionnent",
                Lang::Hi => "इस सर्वर से सूचनाएँ काम कर रही हैं",
                Lang::Id => "Pemberitahuan dari server ini berfungsi",
                Lang::It => "Le notifiche da questo server funzionano",
                Lang::Ja => "このサーバからの通知は正常に届いています",
                Lang::Ko => "이 서버에서 보낸 알림이 정상적으로 작동합니다",
                Lang::Nl => "Meldingen van deze server werken",
                Lang::Pl => "Powiadomienia z tego serwera działają",
                Lang::PtBr => "As notificações deste servidor funcionam",
                Lang::Ru => "Уведомления с этого сервера доходят",
                Lang::Tr => "Bu sunucudan gelen bildirimler çalışıyor",
                Lang::Uk => "Сповіщення з цього сервера надходять",
                Lang::ZhHans => "来自这台服务器的通知正常",
                Lang::ZhHant => "來自這台伺服器的通知正常運作",
            },
            Phrase::Asks => match lang {
                Lang::En => "Asks: {}",
                Lang::Ar => "يسأل: {}",
                Lang::De => "Fragt: {}",
                Lang::Es => "Pregunta: {}",
                Lang::Fr => "Demande : {}",
                Lang::Hi => "पूछ रहा है: {}",
                Lang::Id => "Bertanya: {}",
                Lang::It => "Chiede: {}",
                Lang::Ja => "質問：{}",
                Lang::Ko => "질문: {}",
                Lang::Nl => "Vraagt: {}",
                Lang::Pl => "Pyta: {}",
                Lang::PtBr => "Pergunta: {}",
                Lang::Ru => "Спрашивает: {}",
                Lang::Tr => "Soruyor: {}",
                Lang::Uk => "Запитує: {}",
                Lang::ZhHans => "提问：{}",
                Lang::ZhHant => "提問：{}",
            },
            Phrase::PlanWaits => match lang {
                Lang::En => "A plan waits for approval",
                Lang::Ar => "خطة بانتظار الموافقة",
                Lang::De => "Ein Plan wartet auf Freigabe",
                Lang::Es => "Un plan espera aprobación",
                Lang::Fr => "Un plan attend votre approbation",
                Lang::Hi => "एक योजना मंज़ूरी का इंतज़ार कर रही है",
                Lang::Id => "Rencana menunggu persetujuan",
                Lang::It => "Un piano attende la tua approvazione",
                Lang::Ja => "プランが承認を待っています",
                Lang::Ko => "계획이 승인을 기다리고 있습니다",
                Lang::Nl => "Een plan wacht op goedkeuring",
                Lang::Pl => "Plan czeka na zatwierdzenie",
                Lang::PtBr => "Um plano aguarda aprovação",
                Lang::Ru => "План ждёт утверждения",
                Lang::Tr => "Bir plan onay bekliyor",
                Lang::Uk => "План чекає на затвердження",
                Lang::ZhHans => "有计划等待批准",
                Lang::ZhHant => "有計畫等待核准",
            },
            Phrase::AllowCommand => match lang {
                Lang::En => "Allow the command: {}",
                Lang::Ar => "السماح بالأمر: {}",
                Lang::De => "Befehl erlauben: {}",
                Lang::Es => "Permitir el comando: {}",
                Lang::Fr => "Autoriser la commande : {}",
                Lang::Hi => "कमांड की अनुमति दें: {}",
                Lang::Id => "Izinkan perintah: {}",
                Lang::It => "Consentire il comando: {}",
                Lang::Ja => "コマンドを許可：{}",
                Lang::Ko => "명령 허용: {}",
                Lang::Nl => "Opdracht toestaan: {}",
                Lang::Pl => "Pozwolić na polecenie: {}",
                Lang::PtBr => "Permitir o comando: {}",
                Lang::Ru => "Разрешить команду: {}",
                Lang::Tr => "Komuta izin ver: {}",
                Lang::Uk => "Дозволити команду: {}",
                Lang::ZhHans => "允许命令：{}",
                Lang::ZhHant => "允許指令：{}",
            },
            Phrase::AllowEdit => match lang {
                Lang::En => "Allow the edit to {}",
                Lang::Ar => "السماح بتعديل {}",
                Lang::De => "Änderung an {} erlauben",
                Lang::Es => "Permitir la edición de {}",
                Lang::Fr => "Autoriser la modification de {}",
                Lang::Hi => "{} के संपादन की अनुमति दें",
                Lang::Id => "Izinkan edit pada {}",
                Lang::It => "Consentire la modifica di {}",
                Lang::Ja => "{}の編集を許可",
                Lang::Ko => "{} 편집 허용",
                Lang::Nl => "Wijziging in {} toestaan",
                Lang::Pl => "Pozwolić na edycję {}",
                Lang::PtBr => "Permitir a edição de {}",
                Lang::Ru => "Разрешить правку {}",
                Lang::Tr => "{} dosyasının düzenlenmesine izin ver",
                Lang::Uk => "Дозволити редагування {}",
                Lang::ZhHans => "允许修改{}",
                Lang::ZhHant => "允許修改{}",
            },
            Phrase::AllowOpening => match lang {
                Lang::En => "Allow opening {}",
                Lang::Ar => "السماح بفتح {}",
                Lang::De => "Öffnen von {} erlauben",
                Lang::Es => "Permitir abrir {}",
                Lang::Fr => "Autoriser l’ouverture de {}",
                Lang::Hi => "{} खोलने की अनुमति दें",
                Lang::Id => "Izinkan membuka {}",
                Lang::It => "Consentire l’apertura di {}",
                Lang::Ja => "{}を開くことを許可",
                Lang::Ko => "{} 열기 허용",
                Lang::Nl => "Openen van {} toestaan",
                Lang::Pl => "Pozwolić otworzyć {}",
                Lang::PtBr => "Permitir abrir {}",
                Lang::Ru => "Разрешить открыть {}",
                Lang::Tr => "{} adresinin açılmasına izin ver",
                Lang::Uk => "Дозволити відкрити {}",
                Lang::ZhHans => "允许打开{}",
                Lang::ZhHant => "允許打開{}",
            },
            Phrase::AllowTool => match lang {
                Lang::En => "Allow {}",
                Lang::Ar => "السماح بـ {}",
                Lang::De => "{} erlauben",
                Lang::Es => "Permitir {}",
                Lang::Fr => "Autoriser {}",
                Lang::Hi => "{} की अनुमति दें",
                Lang::Id => "Izinkan {}",
                Lang::It => "Consentire {}",
                Lang::Ja => "{}を許可",
                Lang::Ko => "{} 허용",
                Lang::Nl => "{} toestaan",
                Lang::Pl => "Pozwolić na {}",
                Lang::PtBr => "Permitir {}",
                Lang::Ru => "Разрешить {}",
                Lang::Tr => "{} aracına izin ver",
                Lang::Uk => "Дозволити {}",
                Lang::ZhHans => "允许{}",
                Lang::ZhHant => "允許{}",
            },
            Phrase::Done => match lang {
                Lang::En => "Done",
                Lang::Ar => "تم",
                Lang::De => "Fertig",
                Lang::Es => "Listo",
                Lang::Fr => "Terminé",
                Lang::Hi => "पूर्ण",
                Lang::Id => "Selesai",
                Lang::It => "Finito",
                Lang::Ja => "完了",
                Lang::Ko => "완료",
                Lang::Nl => "Klaar",
                Lang::Pl => "Gotowe",
                Lang::PtBr => "Concluído",
                Lang::Ru => "Готово",
                Lang::Tr => "Bitti",
                Lang::Uk => "Готово",
                Lang::ZhHans => "已完成",
                Lang::ZhHant => "已完成",
            },
            Phrase::DoneWith => match lang {
                Lang::En => "Done. {}",
                Lang::Ar => "تم. {}",
                Lang::De => "Fertig. {}",
                Lang::Es => "Listo. {}",
                Lang::Fr => "Terminé. {}",
                Lang::Hi => "पूर्ण। {}",
                Lang::Id => "Selesai. {}",
                Lang::It => "Finito. {}",
                Lang::Ja => "完了。{}",
                Lang::Ko => "완료. {}",
                Lang::Nl => "Klaar. {}",
                Lang::Pl => "Gotowe. {}",
                Lang::PtBr => "Concluído. {}",
                Lang::Ru => "Готово. {}",
                Lang::Tr => "Bitti. {}",
                Lang::Uk => "Готово. {}",
                Lang::ZhHans => "已完成。{}",
                Lang::ZhHant => "已完成。{}",
            },
            Phrase::LimitRanOut => match lang {
                Lang::En => "Stopped: the limit ran out",
                Lang::Ar => "توقف: نفد الحد",
                Lang::De => "Gestoppt: Das Limit ist aufgebraucht",
                Lang::Es => "Detenido: se agotó el límite",
                Lang::Fr => "Arrêté : la limite est épuisée",
                Lang::Hi => "रुका: सीमा ख़त्म हो गई",
                Lang::Id => "Berhenti: batas habis",
                Lang::It => "Interrotto: il limite è esaurito",
                Lang::Ja => "停止：利用制限に達しました",
                Lang::Ko => "중단됨: 한도에 도달했습니다",
                Lang::Nl => "Gestopt: de limiet is op",
                Lang::Pl => "Zatrzymano: skończył się limit",
                Lang::PtBr => "Interrompido: o limite acabou",
                Lang::Ru => "Остановлено: кончился лимит",
                Lang::Tr => "Durdu: sınır doldu",
                Lang::Uk => "Зупинено: ліміт вичерпано",
                Lang::ZhHans => "已停止：限额已用完",
                Lang::ZhHant => "已停止：已達用量上限",
            },
            Phrase::SignedOutMac => match lang {
                Lang::En => "Stopped: Claude on the Mac isn't signed in",
                Lang::Ar => "توقف: لم يسجّل Claude الدخول على Mac",
                Lang::De => "Gestoppt: Claude auf dem Mac ist nicht angemeldet",
                Lang::Es => "Detenido: Claude en el Mac no ha iniciado sesión",
                Lang::Fr => "Arrêté : Claude n’est pas connecté à son compte sur le Mac",
                Lang::Hi => "रुका: Mac पर Claude साइन इन नहीं है",
                Lang::Id => "Berhenti: Claude di Mac belum masuk",
                Lang::It => "Interrotto: Claude non ha eseguito l’accesso sul Mac",
                Lang::Ja => "停止：MacのClaudeがサインインしていません",
                Lang::Ko => "중단됨: Mac의 Claude에 로그인되어 있지 않습니다",
                Lang::Nl => "Gestopt: Claude op de Mac is niet ingelogd",
                Lang::Pl => "Zatrzymano: Claude na Macu nie jest zalogowany",
                Lang::PtBr => "Interrompido: o Claude no Mac não entrou na conta",
                Lang::Ru => "Остановлено: Claude на Mac не вошёл в аккаунт",
                Lang::Tr => "Durdu: Mac'teki Claude'a giriş yapılmamış",
                Lang::Uk => "Зупинено: Claude на Mac не ввійшов в обліковий запис",
                Lang::ZhHans => "已停止：Mac上的Claude未登录",
                Lang::ZhHant => "已停止：Mac上的Claude未登入",
            },
            Phrase::SignedOutServer => match lang {
                Lang::En => "Stopped: Claude on the server isn't signed in",
                Lang::Ar => "توقف: لم يسجّل Claude الدخول على الخادم",
                Lang::De => "Gestoppt: Claude auf dem Server ist nicht angemeldet",
                Lang::Es => "Detenido: Claude en el servidor no ha iniciado sesión",
                Lang::Fr => "Arrêté : Claude n’est pas connecté à son compte sur le serveur",
                Lang::Hi => "रुका: सर्वर पर Claude साइन इन नहीं है",
                Lang::Id => "Berhenti: Claude di server belum masuk",
                Lang::It => "Interrotto: Claude non ha eseguito l’accesso sul server",
                Lang::Ja => "停止：サーバのClaudeがサインインしていません",
                Lang::Ko => "중단됨: 서버의 Claude에 로그인되어 있지 않습니다",
                Lang::Nl => "Gestopt: Claude op de server is niet ingelogd",
                Lang::Pl => "Zatrzymano: Claude na serwerze nie jest zalogowany",
                Lang::PtBr => "Interrompido: o Claude no servidor não entrou na conta",
                Lang::Ru => "Остановлено: Claude на сервере не вошёл в аккаунт",
                Lang::Tr => "Durdu: sunucudaki Claude'a giriş yapılmamış",
                Lang::Uk => "Зупинено: Claude на сервері не ввійшов в обліковий запис",
                Lang::ZhHans => "已停止：服务器上的Claude未登录",
                Lang::ZhHant => "已停止：伺服器上的Claude未登入",
            },
            Phrase::Error => match lang {
                Lang::En => "Stopped by an error",
                Lang::Ar => "توقف بسبب خطأ",
                Lang::De => "Durch einen Fehler gestoppt",
                Lang::Es => "Detenido por un error",
                Lang::Fr => "Arrêté par une erreur",
                Lang::Hi => "त्रुटि के कारण रुका",
                Lang::Id => "Berhenti karena kesalahan",
                Lang::It => "Interrotto da un errore",
                Lang::Ja => "エラーで停止しました",
                Lang::Ko => "오류로 중단됨",
                Lang::Nl => "Gestopt door een fout",
                Lang::Pl => "Zatrzymano z powodu błędu",
                Lang::PtBr => "Interrompido por um erro",
                Lang::Ru => "Остановлено с ошибкой",
                Lang::Tr => "Bir hata nedeniyle durdu",
                Lang::Uk => "Зупинено через помилку",
                Lang::ZhHans => "因错误而停止",
                Lang::ZhHant => "因錯誤而停止",
            },
            Phrase::ErrorWith => match lang {
                Lang::En => "Stopped by an error: {}",
                Lang::Ar => "توقف بسبب خطأ: {}",
                Lang::De => "Durch einen Fehler gestoppt: {}",
                Lang::Es => "Detenido por un error: {}",
                Lang::Fr => "Arrêté par une erreur : {}",
                Lang::Hi => "त्रुटि के कारण रुका: {}",
                Lang::Id => "Berhenti karena kesalahan: {}",
                Lang::It => "Interrotto da un errore: {}",
                Lang::Ja => "エラーで停止しました：{}",
                Lang::Ko => "오류로 중단됨: {}",
                Lang::Nl => "Gestopt door een fout: {}",
                Lang::Pl => "Zatrzymano z powodu błędu: {}",
                Lang::PtBr => "Interrompido por um erro: {}",
                Lang::Ru => "Остановлено с ошибкой: {}",
                Lang::Tr => "Bir hata nedeniyle durdu: {}",
                Lang::Uk => "Зупинено через помилку: {}",
                Lang::ZhHans => "因错误而停止：{}",
                Lang::ZhHant => "因錯誤而停止：{}",
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_phrase_takes_its_value_in_every_language() {
        let phrases = [
            Phrase::TestMac,
            Phrase::TestServer,
            Phrase::Asks,
            Phrase::PlanWaits,
            Phrase::AllowCommand,
            Phrase::AllowEdit,
            Phrase::AllowOpening,
            Phrase::AllowTool,
            Phrase::Done,
            Phrase::DoneWith,
            Phrase::LimitRanOut,
            Phrase::SignedOutMac,
            Phrase::SignedOutServer,
            Phrase::Error,
            Phrase::ErrorWith,
        ];
        for phrase in phrases {
            let takes = phrase.text(Lang::En).contains("{}");
            for lang in Lang::ALL {
                let text = phrase.text(lang);
                assert_eq!(text.matches("{}").count(), usize::from(takes), "{phrase:?} in {lang:?}: {text}");
            }
        }
    }

    #[test]
    fn knows_the_phones_names_for_languages() {
        assert_eq!(Lang::of(Some("pt-BR")), Lang::PtBr);
        assert_eq!(Lang::of(Some("zh-Hant")), Lang::ZhHant);
        assert_eq!(Lang::of(Some("zh_TW")), Lang::ZhHant);
        assert_eq!(Lang::of(Some("zh-Hans-CN")), Lang::ZhHans);
        assert_eq!(Lang::of(Some("uk")), Lang::Uk);
        assert_eq!(Lang::of(Some("de_AT")), Lang::De);
        assert_eq!(Lang::of(Some("sv")), Lang::En);
        assert_eq!(Lang::of(None), Lang::En);
    }
}
