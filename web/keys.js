'use strict';
const KeyMap = (() => {
    const esc = '\x1b';
    const finals = {'↑':'A','↓':'B','→':'C','←':'D',Home:'H',End:'F',F1:'P',F2:'Q',F3:'R',F4:'S'};
    const codes = {Ins:2,Del:3,PgUp:5,PgDn:6,F5:15,F6:17,F7:18,F8:19,F9:20,F10:21,F11:23,F12:24};
    function key(name, mods, application=false) {
        const x = 1 + (mods.Shift ? 1 : 0) + (mods.Alt ? 2 : 0) + (mods.Ctrl ? 4 : 0);
        if (finals[name]) {
            if (x > 1) return esc+'[1;'+x+finals[name];
            return esc+(application || name.startsWith('F') ? 'O' : '[')+finals[name];
        }
        if (codes[name]) return esc+'['+codes[name]+(x>1 ? ';'+x : '')+'~';
        if (name==='Tab' && mods.Shift) return esc+'[Z';
        return (mods.Alt ? esc : '')+({Esc:esc,Tab:'\t','↵':'\r','⌫':'\x7f'}[name]||'');
    }
    function text(data, mods) {
        if (data.length!==1) return data;
        let ch = data;
        if (mods.Shift) {
            const i = "1234567890-=[]\\;',./".indexOf(ch);
            ch = i<0 ? ch.toUpperCase() : '!@#$%^&*()_+{}|:"<>?'[i];
        }
        if (mods.Ctrl) {
            const code = ch.toUpperCase().charCodeAt(0);
            if (code>=64 && code<=95) ch=String.fromCharCode(code&31);
            else if (ch===' ' || ch==='2') ch='\x00';
            else if (ch==='?') ch='\x7f';
        }
        return (mods.Alt ? esc : '')+ch;
    }
    return {key,text};
})();
if (typeof module!=='undefined') module.exports=KeyMap;
